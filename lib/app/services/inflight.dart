/// 把「同一时刻的相同请求」合并成一次，所有调用方共享同一个 Future。
///
/// 首次进歌单页时 SongsPage 和 HomePage 会同时各拉一遍歌单（日志里两条
/// 「云端歌单」间隔 15ms），合并后只打一次网络。
///
/// **清理必须用块体回调**：`Map.remove` 返回的正是那个 Future 本身，如果写成
/// `whenComplete(() => map.remove(k))`，`whenComplete` 会去等回调返回的
/// Future —— 也就是等自己 —— 永久挂起。8.8.35 就是这样让首页白屏转圈的。
/// 这里用 `then<void>` + 块体 `release()` 规避。
class InFlight<T> {
  final Map<String, Future<T>> _map = {};

  /// 同一 [key] 在飞时直接返回那个 Future；否则执行 [body] 并登记。
  Future<T> run(String key, Future<T> Function() body) {
    final pending = _map[key];
    if (pending != null) return pending;
    final future = body();
    _map[key] = future;
    void release() {
      if (identical(_map[key], future)) _map.remove(key);
    }

    // 成功与失败都要释放，否则一次失败会把后续同类请求永久钉在旧 Future 上。
    future.then<void>((_) => release(), onError: (Object _) => release());
    return future;
  }

  /// 当前在飞的键数量（测试用）。
  int get pendingCount => _map.length;

  void clear() => _map.clear();
}
