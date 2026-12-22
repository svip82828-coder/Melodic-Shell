import 'dart:io';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../state/song_state.dart';

/// 本机本地音乐：从 iOS「文件」App 选文件夹 / 音频文件导入后可直接播放。
///
/// 对齐 puretone 的 iOS 做法：用 UIDocumentPickerViewController 打开系统「文件」
/// 选择器（选文件夹 asCopy:false / 选音频 asCopy:true），选中的音频统一复制进
/// App 沙盒的 `Documents/Imported` 目录，之后不用安全作用域书签也能随时读。
class LocalMusicService {
  LocalMusicService._();
  static final LocalMusicService instance = LocalMusicService._();

  static const MethodChannel _channel = MethodChannel('melodic/local_files');

  /// 已导入的本地歌曲（刷新后更新）。
  final ValueNotifier<List<SongEntity>> songs =
      ValueNotifier<List<SongEntity>>(const []);

  bool get supported => !kIsWeb && Platform.isIOS;

  /// 打开「文件」App 选一个文件夹，导入其中（含子目录）的音频。
  Future<int> importFolder() => _import('pickFolder');

  /// 打开「文件」App 选若干音频文件导入。
  Future<int> importFiles() => _import('pickFiles');

  /// 打开「文件」App 并定位到 App 的下载目录（只是浏览）。
  Future<void> browseDownloads() async {
    if (!supported) return;
    try {
      await _channel.invokeMethod('browseDownloads');
    } catch (e) {
      debugPrint('[本地音乐] 打开目录失败：$e');
    }
  }

  Future<int> _import(String method) async {
    if (!supported) return 0;
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(method);
      if (res == null || res['cancelled'] == true) return 0;
      final files = res['files'];
      final count = files is List ? files.length : 0;
      await refresh();
      return count;
    } on PlatformException catch (e) {
      debugPrint('[本地音乐] 导入失败（$method）：${e.message}');
      return 0;
    } catch (e) {
      debugPrint('[本地音乐] 导入失败（$method）：$e');
      return 0;
    }
  }

  /// 重新扫描 Documents/Imported 里的音频并刷新 [songs]。
  Future<void> refresh() async {
    if (!supported) {
      songs.value = const [];
      return;
    }
    try {
      final raw = await _channel
          .invokeListMethod<Map<dynamic, dynamic>>('listImported');
      final list = <SongEntity>[];
      for (final m in raw ?? const <Map<dynamic, dynamic>>[]) {
        final path = (m['path'] ?? '').toString();
        if (path.isEmpty) continue;
        final file = File(path);
        if (!await file.exists()) continue;
        final size = m['size'] is num ? (m['size'] as num).toInt() : 0;
        final song = _songFromFile(file, size);
        if (song != null) list.add(song);
      }
      songs.value = list;
    } catch (e) {
      debugPrint('[本地音乐] 扫描失败：$e');
    }
  }

  /// 删除导入的本地文件并刷新列表。
  Future<void> delete(SongEntity song) async {
    final path = song.uri;
    if (path == null || path.isEmpty) return;
    try {
      await _channel.invokeMethod('deleteImported', {'path': path});
    } catch (e) {
      debugPrint('[本地音乐] 删除失败：$e');
    }
    await refresh();
  }

  SongEntity? _songFromFile(File file, int size) {
    final name = file.path.split(Platform.pathSeparator).last;
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';

    String? title;
    String? artist;
    String? album;
    int? durationMs;
    int? bitrate;
    int? sampleRate;
    try {
      final meta = readMetadata(file, getImage: false);
      title = meta.title?.trim();
      artist = meta.artist?.trim();
      album = meta.album?.trim();
      durationMs = meta.duration?.inMilliseconds;
      bitrate = meta.bitrate;
      sampleRate = meta.sampleRate;
    } catch (_) {
      // 标签解析失败就用文件名兜底，不影响播放。
    }

    return SongEntity(
      id: 'local:${file.path}',
      title: (title != null && title.isNotEmpty) ? title : base,
      artist: (artist != null && artist.isNotEmpty) ? artist : '未知歌手',
      album: (album != null && album.isNotEmpty) ? album : null,
      uri: file.path,
      durationMs: durationMs,
      fileSize: size > 0 ? size : null,
      bitrate: bitrate,
      sampleRate: sampleRate,
      format: ext.isNotEmpty ? ext : null,
    );
  }
}
