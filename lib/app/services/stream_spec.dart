import 'package:flutter/foundation.dart';

import '../state/song_state.dart';
import 'download/download_service.dart';
import 'lxscript/lx_source_manager.dart';
import 'player_service.dart';
import 'unblock/unblock_source.dart';

/// 在线歌的「音频规格」：实际在播的文件是什么格式、多大、大概多少码率。
///
/// 只在打开歌曲详情（播放页「更多」/ 已下载的在线歌）时探一次，不在播放路径上
/// 反复发请求。换了档位但「下一曲生效」还没切歌时，按「正在播的这条流解析时用的
/// 档位」去探，保证显示的是当前这首的真实规格。
class StreamSpec {
  StreamSpec._();

  /// 缓存 key = 歌曲 id + 探测档位：同一首歌换了档位重新播时不会拿旧规格。
  static final Map<String, String> _cache = {};
  static final Map<String, (String?, int)> _rawCache = {};

  static bool isOnline(SongEntity s) =>
      s.isNetease || s.isQQ || s.isKugou || s.isKuwo || s.isMigu;

  /// 这首歌该按哪个档位探测：正在播的用「解析时用的档位」，
  /// 其它（如已下载的在线歌）用当前生效档位。
  static String _qualityFor(SongEntity song) {
    final player = PlayerService.instance;
    if (player.currentSong.value?.id == song.id) {
      final q = player.playingQualityId;
      if (q != null && q.trim().isNotEmpty) return q.trim().toLowerCase();
    }
    final q = UnblockSourceService.instance.effectiveQuality;
    return q.trim().toLowerCase();
  }

  static String _key(SongEntity song) => '${song.id}|${_qualityFor(song)}';

  /// 探测某首歌当前真实流的 (格式, 大小字节)。取不到返回 (null, 0)。
  static Future<(String?, int)> probeRaw(SongEntity song) async {
    final key = _key(song);
    final hit = _rawCache[key];
    if (hit != null) return hit;
    try {
      String? format;
      var size = 0;
      final local = DownloadService.instance.localFileFor(song.id);
      if (local != null) {
        size = await local.length();
        final raf = await local.open();
        final head = await raf.read(16);
        await raf.close();
        format = formatOf(head);
      } else {
        final url = await PlayerService.instance.onlineStreamUrlFor(
          song,
          quality: _qualityFor(song),
        );
        if (url == null) return (null, 0);
        final probe = await LxSourceManager.probeAudio(url);
        if (probe.format == null) return (null, 0);
        format = probe.format;
        size = probe.size;
      }
      final result = (format, size);
      if (_rawCache.length > 500) _rawCache.clear();
      _rawCache[key] = result;
      return result;
    } catch (e) {
      debugPrint('[流信息] ${song.id} 探测失败：$e');
      return (null, 0);
    }
  }

  static Future<String?> describe(SongEntity song) async {
    final key = _key(song);
    final hit = _cache[key];
    if (hit != null) return hit;
    final raw = await probeRaw(song);
    if (raw.$1 == null) return null;
    final text = compose(raw.$1, raw.$2, song.durationMs ?? 0);
    if (text != null) {
      final tier = tierLabel(raw.$2, song.durationMs ?? 0);
      final full = tier.isEmpty ? text : '$tier · $text';
      if (_cache.length > 500) _cache.clear();
      _cache[key] = full;
      return full;
    }
    return text;
  }

  /// 按实际码率认档位（详情页「音频规格」开头显示）：母带 / Hi-Res / 无损 / 高品 / 标准。
  static String tierLabel(int size, int durationMs) {
    if (size <= 0 || durationMs <= 0) return '';
    final kbps = (size * 8 / durationMs).round();
    if (kbps >= 1800) return '母带 Master';
    if (kbps >= 1100) return 'Hi-Res';
    if (kbps >= 600) return '无损';
    if (kbps >= 240) return '高品 320k';
    return '标准 128k';
  }

  /// 按文件头认格式。
  static String? formatOf(List<int> head) {
    bool at(String s, [int i = 0]) =>
        head.length >= i + s.length &&
        String.fromCharCodes(head.sublist(i, i + s.length)) == s;
    if (at('fLaC')) return 'FLAC';
    if (at('ftyp', 4)) return 'M4A';
    if (at('OggS')) return 'OGG';
    if (at('RIFF')) return 'WAV';
    if (at('ID3') || (head.length >= 2 && head[0] == 0xFF)) return 'MP3';
    return null;
  }

  /// 「FLAC · 32.4MB · 约 960kbps」；没有大小 / 时长就省掉那一段。
  @visibleForTesting
  static String? compose(String? format, int size, int durationMs) {
    if (format == null || format.isEmpty) return null;
    final parts = <String>[format];
    if (size > 0) parts.add('${(size / 1048576).toStringAsFixed(1)}MB');
    if (size > 0 && durationMs > 0) {
      final kbps = (size * 8 / durationMs).round(); // 字节×8 / 毫秒 = kbit/s
      parts.add('约 ${kbps}kbps');
    }
    return parts.join(' · ');
  }

  @visibleForTesting
  static void resetForTest() {
    _cache.clear();
    _rawCache.clear();
  }

  /// 清掉某首在线歌的规格缓存（重新探测用）。
  static void invalidate(String songId) {
    final prefix = '$songId|';
    _cache.removeWhere((k, _) => k.startsWith(prefix));
    _rawCache.removeWhere((k, _) => k.startsWith(prefix));
  }
}
