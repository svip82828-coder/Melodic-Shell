import 'package:flutter/material.dart';

import '../../app/services/download/download_service.dart';

/// 歌曲行尾的下载进度小圆圈。
///
/// 正在下载时显示：有进度值走进度环，总大小未知（-1）时转圈；
/// 下完 / 失败（进度表里没这条了）自动消失，返回 SizedBox.shrink()。
/// 所有列出歌曲的页面（歌曲列表 / 搜索 / 首页最新歌曲 / 歌单 / 收藏 / 最近播放）
/// 都放这一个，长按 → 下载后就能看到进度。
class SongDownloadProgress extends StatelessWidget {
  const SongDownloadProgress({
    super.key,
    required this.songId,
    this.size = 18,
    this.color,
  });

  final String songId;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Map<String, double>>(
      valueListenable: DownloadService.instance.progress,
      builder: (context, progress, _) {
        final value = progress[songId];
        if (value == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: SizedBox(
            width: size,
            height: size,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              value: (value >= 0 && value <= 1) ? value : null,
              color: color ?? Theme.of(context).colorScheme.primary,
            ),
          ),
        );
      },
    );
  }
}
