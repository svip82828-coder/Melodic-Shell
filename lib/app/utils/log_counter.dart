import 'package:flutter/foundation.dart';

/// 高频重复日志折叠器。
///
/// 预取一批歌时常会一口气打出几十行同样的「超时 / 无地址」，很难看。
/// 这里按原因累计，每 [every] 条打一行汇总，例如：
/// `[CIT] 已累计 20 条：超时 18 · HTTP 502 2`。
class LogCounter {
  LogCounter(this.tag, {this.every = 20});

  /// 日志前缀（如 `CIT`、`酷狗`、`QQ`、`脚本`）。
  final String tag;

  /// 每累计多少条输出一次汇总。
  final int every;

  int _total = 0;
  final Map<String, int> _reasons = {};

  /// 记一条 [reason]；到 [every] 的整数倍时输出一行汇总。
  void hit(String reason) {
    _total++;
    _reasons[reason] = (_reasons[reason] ?? 0) + 1;
    if (_total % every == 0) {
      final detail = _reasons.entries
          .map((e) => '${e.key} ${e.value}')
          .join(' · ');
      _reasons.clear();
      debugPrint('[$tag] 已累计 $_total 条：$detail');
    }
  }
}
