import '../kugou/kugou_playback_service.dart';
import '../kuwo/kuwo_playback_service.dart';
import '../lxscript/lx_source_manager.dart';
import '../migu/migu_playback_service.dart';
import '../netease/netease_playback_service.dart';
import '../qq/qq_playback_service.dart';

/// 脚本音源有变化（导入 / 启停 / 删除 / 调整顺序）或音源设置保存后：
/// 清掉各平台已解析的地址缓存、不可播标记，以及脚本熔断 / 平台亲和，
/// 让新配置立即生效 —— 不用再回音源页点一次「保存」。
void clearUnblockPlaybackCaches() {
  QQPlaybackService.instance.clear();
  KugouPlaybackService.instance.clear();
  KuwoPlaybackService.instance.clear();
  MiguPlaybackService.instance.clear();
  NetEasePlaybackService.instance.clear();
  LxSourceManager.instance.resetForConfigChange();
}
