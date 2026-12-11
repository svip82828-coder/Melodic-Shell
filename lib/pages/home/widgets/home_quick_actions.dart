import 'package:flutter/material.dart';

import '../../../app/state/settings_state.dart';
import '../../../components/common/content_frame.dart';

/// 首页功能入口卡片数据
class HomeQuickAction {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  /// 卡片上的「直接播放」按钮回调。为 null 时不显示按钮。
  final VoidCallback? onPlay;

  /// 这张卡发起的队列当前是否正在播放。true 时按钮显示暂停图标。
  /// 由调用方判定（不能只看播放器在不在播——用户可能在别处换了歌）。
  final bool isPlaying;

  /// 卡片强调色：渐变背景 + 图标 + 播放按钮的主色调。
  /// 不同入口用不同色相，避免千篇一律。
  final Color accent;

  const HomeQuickAction({
    required this.icon,
    required this.title,
    this.subtitle = '',
    this.onTap,
    this.onPlay,
    this.isPlaying = false,
    this.accent = const Color(0xFF3B82F6),
  });
}

/// 首页功能入口 — 收藏 / 最近播放，2×1 一行两列。
///
/// 每张卡片用专属强调色的渐变背景 + 大号水印图标（右侧背景），
/// 文字在左上，右下白色播放按钮，形成简洁的视觉焦点。
class HomeQuickActions extends StatelessWidget {
  final List<HomeQuickAction> actions;

  const HomeQuickActions({super.key, required this.actions});

  @override
  Widget build(BuildContext context) {
    // 套一层：改「内容框」的样式 / 颜色 / 透明度时这两张卡要跟着重画。
    return AppUnitFrameBuilder(
      builder: (context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < actions.length; i++) ...[
            if (i > 0) const SizedBox(width: 12),
            Expanded(child: _QuickActionCard(action: actions[i])),
          ],
        ],
      ),
    );
  }
}

class _QuickActionCard extends StatelessWidget {
  final HomeQuickAction action;

  const _QuickActionCard({required this.action});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final accent = action.accent;
    final onPlay = action.onPlay;
    final isTv = AppLayoutSettings.tvMode.value;

    // 加框时垫上「框里面的底色」再叠强调色，并带上「框内厚度」的投影 ——
    // 以前只有描边跟着走，调厚度时别的框有立体阴影、这两张没有。
    final fill = appUnitFill(context);
    Color tint(double a) => fill == null
        ? accent.withValues(alpha: a)
        : Color.alphaBlend(accent.withValues(alpha: a), fill);
    return Container(
      height: isTv ? 104 : 80,
      decoration: BoxDecoration(
        // 强调色渐变背景，让卡片有立体感
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [tint(0.20), tint(0.08)],
        ),
        borderRadius: BorderRadius.circular(20),
        // 同四宫格：描边统一听「内容框」那组设置。
        border: appUnitBorder(context, accent: accent),
        boxShadow: appUnitShadow(context),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: action.onTap,
            child: Stack(
              children: [
                // 水印图标：贴右侧、垂直居中。原来 92 且压在右下角，爱心几乎
                // 占满整张卡还被切掉一半；现在只是文字右边的一个配图。
                Positioned(
                  right: 14,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: Icon(
                      action.icon,
                      size: 34,
                      color: accent.withValues(alpha: 0.55),
                    ),
                  ),
                ),
                // 文字：垂直居中。有播放按钮时右侧给它让位，没有就铺满。
                Padding(
                  // 右边给水印图标让出位置（有播放按钮时让得更多）。
                  padding: EdgeInsets.fromLTRB(
                    16,
                    0,
                    onPlay != null ? 60 : 56,
                    0,
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        action.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.2,
                        ),
                      ),
                      const SizedBox(height: 2),
                      if (action.subtitle.isNotEmpty)
                        Text(
                          action.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                // 直接播放按钮 — 右下角绝对定位（白色圆底 + 强调色三角）
                if (onPlay != null)
                  Positioned(
                    right: 12,
                    bottom: 12,
                    child: Container(
                      width: isTv ? 48 : 38,
                      height: isTv ? 48 : 38,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.14),
                            blurRadius: 10,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: onPlay,
                          child: Icon(
                            action.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: isTv ? 28 : 24,
                            color: accent,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
