import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../player_service.dart';
import 'feiniu_source.dart';
import 'music_source.dart';
import 'netease_source.dart';
import 'qq_source.dart';
import 'kugou_source.dart';
import 'migu_source.dart';
import 'kuwo_source.dart';

/// 当前音乐数据源。
///
/// 首页从这里取源，切换后重新加载。**不参与登录门控** —— 飞牛账号仍是 App
/// 的入口，网易云是叠加上去的第二个源，不是替代品。上一版把源切换做进门控，
/// 结果冷启动和退出都别扭。
class MusicSourceRegistry {
  MusicSourceRegistry._();

  static final MusicSourceRegistry instance = MusicSourceRegistry._();

  static const String _prefsKey = 'setting_active_music_source';

  /// 所有可选源。顺序即「我的」页面里的展示顺序。
  /// 五个在线源：酷狗、酷我、网易、扣扣、咪咕。飞牛是自己的曲库，放最前。
  static final List<MusicSource> all = [
    FeiniuSource.instance,
    KugouSource.instance,
    KuwoSource.instance,
    NetEaseSource.instance,
    QQSource.instance,
    MiguSource.instance,
  ];

  final ValueNotifier<MusicSource> current = ValueNotifier(
    FeiniuSource.instance,
  );

  /// 当前源的**内容**发生变化（登录 / 登出）时自增。
  ///
  /// 光监听 [current] 不够：源没换、但登录了，首页照样得重新拉一次 ——
  /// 否则登录完回到首页，收藏和最近播放还是登录前那份空数据。
  final ValueNotifier<int> revision = ValueNotifier(0);

  void notifyContentChanged() => revision.value++;

  Future<void>? _loading;

  Future<void> ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefsKey);
      // 新装默认酷狗（用户定的）；老用户选过什么就还是什么。
      if (saved == null) {
        current.value = KugouSource.instance;
        return;
      }
      current.value = all.firstWhere(
        (s) => s.id == saved,
        orElse: () => FeiniuSource.instance,
      );
    } catch (_) {
      // 读不出来就用飞牛，别卡住启动。
    } finally {
      _syncPlayerRoamSupport();
    }
  }

  /// 把「当前源有没有漫游链」同步给播放器。
  ///
  /// roam-start / roam-next 是飞牛独有的。不同步的话，换到网易云之后播到
  /// 队尾播放器还会去起飞牛的漫游链，把正在放的歌整个换掉。放在这里而不是
  /// 首页，是因为首页可能已经被销毁，而播放器一直活着。
  void _syncPlayerRoamSupport() {
    PlayerService.instance.roamChainSupported = current.value.id == 'feiniu';
  }

  Future<void> setCurrent(MusicSource source) async {
    if (identical(current.value, source)) return;
    current.value = source;
    _syncPlayerRoamSupport();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, source.id);
    } catch (_) {}
  }

  /// 飞牛没连上（登出 / 删光账号）时别停在飞牛源上。
  ///
  /// 登出会清空 API 的 baseUrl，飞牛源随之不可用；还停在它上面的话，首页每个
  /// 请求都成了无 host 的相对地址，刷一屏 "No host specified" 还一片空白。
  /// 「我的」页点飞牛卡那条路早有同样的拦截，登出 / 删号这条路漏了。退回新装
  /// 默认的酷狗（和 [_load] 的默认一致）；重新登录后在「我的」点飞牛卡即可切回。
  Future<void> leaveFeiniuIfUnavailable() async {
    final src = current.value;
    if (src.id != 'feiniu' || src.isAvailable) return;
    await setCurrent(KugouSource.instance);
  }

  MusicSource byId(String id) =>
      all.firstWhere((s) => s.id == id, orElse: () => FeiniuSource.instance);
}
