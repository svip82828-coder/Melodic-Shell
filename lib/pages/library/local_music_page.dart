import 'package:flutter/material.dart';

import '../../app/services/local_music_service.dart';
import '../../app/services/player_service.dart';
import '../../app/state/song_state.dart';
import '../../components/index.dart';

/// 本地音乐：从 iOS「文件」App 选文件夹 / 音频文件导入，存进 App 沙盒后可直接播放。
class LocalMusicPage extends StatefulWidget {
  const LocalMusicPage({super.key});

  @override
  State<LocalMusicPage> createState() => _LocalMusicPageState();
}

class _LocalMusicPageState extends State<LocalMusicPage> {
  final _service = LocalMusicService.instance;
  final _player = PlayerService.instance;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _service.songs.addListener(_onSongsChanged);
    _service.refresh();
  }

  @override
  void dispose() {
    _service.songs.removeListener(_onSongsChanged);
    super.dispose();
  }

  void _onSongsChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _import(bool folder) async {
    if (_busy) return;
    setState(() => _busy = true);
    final count = folder
        ? await _service.importFolder()
        : await _service.importFiles();
    if (!mounted) return;
    setState(() => _busy = false);
    AppToast.showGlobal(count > 0 ? '已导入 $count 个音频文件' : '没有导入文件');
  }

  Future<void> _play(int index) async {
    final list = List<SongEntity>.of(_service.songs.value);
    if (index < 0 || index >= list.length) return;
    await _player.playQueue(list, index);
  }

  Future<void> _confirmDelete(SongEntity song) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除本地音乐'),
        content: Text('确定删除「${song.title}」？文件会从 App 里删掉。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _service.delete(song);
  }

  String _durationText(int? ms) {
    if (ms == null || ms <= 0) return '';
    final total = ms ~/ 1000;
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final songs = _service.songs.value;
    return AppPageScaffold(
      appBar: const AppTopBar(title: '本地音乐'),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _busy ? null : () => _import(true),
                    icon: const Icon(Icons.folder_open_rounded, size: 18),
                    label: const Text('打开文件夹'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : () => _import(false),
                    icon: const Icon(Icons.audio_file_rounded, size: 18),
                    label: const Text('选择音频文件'),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: songs.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        '还没有本地音乐\n点上面按钮，从「文件」App 选文件夹或音频文件导入',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 14,
                          height: 1.6,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: songs.length,
                    itemBuilder: (context, i) {
                      final song = songs[i];
                      final meta = [
                        song.artist,
                        if (_durationText(song.durationMs).isNotEmpty)
                          _durationText(song.durationMs),
                        if ((song.format ?? '').isNotEmpty)
                          song.format!.toUpperCase(),
                      ].join(' · ');
                      return ListTile(
                        leading: Icon(
                          Icons.music_note_rounded,
                          color: scheme.primary,
                        ),
                        title: Text(
                          song.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          meta,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: IconButton(
                          tooltip: '删除',
                          icon: const Icon(Icons.delete_outline_rounded),
                          onPressed: () => _confirmDelete(song),
                        ),
                        onTap: () => _play(i),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
