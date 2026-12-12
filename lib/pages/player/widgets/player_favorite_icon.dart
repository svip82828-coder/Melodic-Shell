import 'package:flutter/material.dart';

import '../../../app/services/song_actions_service.dart';
import '../../../app/state/song_state.dart';
import '../../../components/feedback/app_toast.dart';

/// 播放页的「收藏」心形按钮。
///
/// 原来在播放页底部操作栏里，现在挪到顶部歌名那一行；底部那个位置让给音质
/// 切换。两处（顶栏、其它调用点）共用这一个，别再各写一份收藏逻辑。
class PlayerFavoriteIcon extends StatefulWidget {
  const PlayerFavoriteIcon({
    super.key,
    required this.song,
    this.size = 24,
    this.color,
  });

  final SongEntity? song;
  final double size;

  /// 未收藏时的颜色，默认跟随 `onSurface`。
  final Color? color;

  @override
  State<PlayerFavoriteIcon> createState() => _PlayerFavoriteIconState();
}

class _PlayerFavoriteIconState extends State<PlayerFavoriteIcon> {
  bool _isFavorite = false;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _loadFavoriteState();
  }

  @override
  void didUpdateWidget(covariant PlayerFavoriteIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.song?.id != widget.song?.id) {
      _loadFavoriteState();
    }
  }

  Future<void> _loadFavoriteState() async {
    final song = widget.song;
    if (song == null) {
      if (mounted) {
        setState(() {
          _isFavorite = false;
          _loading = false;
        });
      }
      return;
    }
    setState(() => _loading = true);
    try {
      // 按来源取收藏态（飞牛查 NAS，网易/酷狗/QQ 各回各家）。
      final fav = await SongActionsService.instance.isFavorite(song);
      if (!mounted || widget.song?.id != song.id) return;
      setState(() {
        _isFavorite = fav;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggleFavorite() async {
    final song = widget.song;
    if (_loading || song == null) return;
    setState(() => _loading = true);
    final next = !_isFavorite;
    try {
      await SongActionsService.instance.setFavorite(song, next);
      if (!mounted) return;
      setState(() {
        _isFavorite = next;
        _loading = false;
      });
      AppToast.show(context, next ? '已收藏' : '已取消收藏');
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      AppToast.show(
        context,
        SongActionsService.describeError(e),
        type: ToastType.error,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      visualDensity: const VisualDensity(horizontal: -4, vertical: -4),
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tightFor(
        width: widget.size + 10,
        height: widget.size + 10,
      ),
      tooltip: _isFavorite ? '取消收藏' : '收藏',
      icon: Icon(
        _isFavorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        color: _isFavorite
            ? Colors.deepOrangeAccent
            : (widget.color ?? scheme.onSurface.withValues(alpha: 0.72)),
        size: widget.size,
      ),
      onPressed: widget.song == null || _loading ? null : _toggleFavorite,
    );
  }
}
