import 'dart:ui';

import 'package:flutter/material.dart';

import '../../app/router/app_router.dart';
import '../../app/services/source/music_source.dart';
import '../../app/services/source/music_source_registry.dart';

/// 首页左上角的音源切换。
///
/// 菜单是一块圆角毛玻璃，每个源自己再套一个小框。名字去掉「音乐」，图标留下。
class HomeSourceSwitcher extends StatelessWidget {
  const HomeSourceSwitcher({super.key});

  static String shortName(String label) {
    // 飞牛这一项两个入口都写全称，不把「音乐」裁掉。
    if (label == '飞牛音乐') return label;
    const suffix = '音乐';
    if (label.endsWith(suffix) && label.length > suffix.length) {
      return label.substring(0, label.length - suffix.length);
    }
    return label;
  }

  /// 比纯白略灰一点，毛玻璃底下还能透出封面。
  static Color _panelFill(ColorScheme scheme) {
    final gray = Color.alphaBlend(
      scheme.onSurface.withValues(alpha: 0.06),
      scheme.surface,
    );
    return gray.withValues(alpha: 0.9);
  }

  @override
  Widget build(BuildContext context) {
    final registry = MusicSourceRegistry.instance;
    return ValueListenableBuilder<MusicSource>(
      valueListenable: registry.current,
      builder: (context, current, _) {
        final scheme = Theme.of(context).colorScheme;
        return Align(
          alignment: Alignment.centerLeft,
          child: _Glass(
            radius: 20,
            fill: _panelFill(scheme),
            border: scheme.outlineVariant,
            onTap: () => _open(context, current),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 5, 10, 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _SourceIcon(source: current, size: 18),
                  const SizedBox(width: 6),
                  Text(
                    shortName(current.label),
                    style: TextStyle(
                      color: scheme.onSurface,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  Icon(Icons.expand_more, size: 18, color: scheme.onSurface),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _open(BuildContext context, MusicSource current) async {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final origin = box.localToGlobal(Offset.zero);
    final selected = await showGeneralDialog<MusicSource>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭音源列表',
      barrierColor: Colors.transparent,
      pageBuilder: (dialogContext, _, _) {
        return SizedBox.expand(
          child: Stack(
            children: [
              Positioned(
                left: origin.dx,
                top: origin.dy + box.size.height + 6,
                child: _SourceMenu(
                  current: current,
                  onPick: (source) => Navigator.of(dialogContext).pop(source),
                ),
              ),
            ],
          ),
        );
      },
    );
    if (selected == null || !context.mounted) return;
    if (identical(selected, current)) return;
    if (selected.id == 'feiniu' && !selected.isAvailable) {
      await Navigator.pushNamed(context, AppRoutes.accounts);
      return;
    }
    await MusicSourceRegistry.instance.setCurrent(selected);
  }
}

class _Glass extends StatelessWidget {
  const _Glass({
    required this.radius,
    required this.fill,
    required this.border,
    required this.child,
    this.onTap,
  });

  final double radius;
  final Color fill;
  final Color border;
  final Widget child;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final panel = ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: border),
          ),
          child: child,
        ),
      ),
    );
    if (onTap == null) return panel;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(radius),
        onTap: onTap,
        child: panel,
      ),
    );
  }
}

class _SourceIcon extends StatelessWidget {
  const _SourceIcon({required this.source, required this.size});

  final MusicSource source;
  final double size;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: Image.asset(
        source.assetIcon,
        width: size,
        height: size,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) =>
            Icon(source.icon, size: size, color: source.accent),
      ),
    );
  }
}

class _SourceMenu extends StatelessWidget {
  const _SourceMenu({required this.current, required this.onPick});

  final MusicSource current;
  final ValueChanged<MusicSource> onPick;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sources = MusicSourceRegistry.all;
    return _Glass(
      radius: 18,
      fill: HomeSourceSwitcher._panelFill(scheme),
      border: scheme.outlineVariant,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < sources.length; i++) ...[
              if (i > 0) const SizedBox(height: 6),
              _SourceChip(
                source: sources[i],
                selected: identical(sources[i], current),
                onTap: () => onPick(sources[i]),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SourceChip extends StatelessWidget {
  const _SourceChip({
    required this.source,
    required this.selected,
    required this.onTap,
  });

  final MusicSource source;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = selected
        ? scheme.onSurface.withValues(alpha: 0.10)
        : scheme.surface.withValues(alpha: 0.72);
    return Material(
      color: fill,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected
              ? scheme.onSurface.withValues(alpha: 0.18)
              : scheme.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 7, 14, 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _SourceIcon(source: source, size: 18),
              const SizedBox(width: 8),
              Text(
                HomeSourceSwitcher.shortName(source.label),
                style: TextStyle(
                  color: scheme.onSurface,
                  fontSize: 14,
                  fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
