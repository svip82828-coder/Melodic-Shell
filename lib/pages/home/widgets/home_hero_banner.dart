import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../../../app/services/feiniu/api_client.dart';
import '../../../app/services/lyrics/lyrics_service.dart';
import '../../../app/services/player_service.dart';
import '../../../app/state/settings_layout_state.dart';
import '../../../app/state/song_state.dart';
import '../../../app/utils/cover_dominant_color.dart';
import '../../../components/focus/tv_focusable.dart';
import '../../../components/player/radar_play_button.dart';

/// 封面地址：非飞牛的源（网易云等）在 coverId 里存的就是完整公网直链，
/// 直接用；飞牛的才去拼 `/static/cover`。
///
/// 与 `ArtworkWidget` 同一套判断 —— 这里漏了分流，就会出现「歌能播、
/// 下面列表有图、唯独大图没图」。
String _heroCoverUrl(String coverId, SongEntity? song) {
  if (coverId.startsWith('http')) return coverId;
  return FeiNiuApiClient.instance.coverUrl(
    coverId,
    size: FeiNiuApiClient.coverRequestSize,
    updatedAt: song?.updatedAt,
  );
}

/// 公网直链**不能带飞牛的认证头**，跨域发 Cookie 会被拒。
Map<String, String>? _heroCoverHeaders(String coverId) =>
    coverId.startsWith('http') ? null : FeiNiuApiClient.imageAuthHeaders();

/// 首页顶部 100% 宽 Hero Banner。
///
/// 漫游/今日推荐歌曲封面铺满整卡，底部渐变遮罩保证文字可读，
/// 右下角大播放按钮进入播放。封面是首页最关键的视觉元素。
class HomeHeroBanner extends StatelessWidget {
  final SongEntity? song;
  final VoidCallback onPlay;
  final String label;

  /// 这首 hero 歌当前是否正在播放。true 时大按钮显示暂停图标。
  final bool isPlaying;

  /// 这首 hero 歌是否就是播放器当前那首（**不管在播还是暂停**）。
  ///
  /// 和 [isPlaying] 分开是必须的：只有它为 true 时，卡片上显示实时歌词和
  /// 进度才是对的 —— 否则你在听别的歌，卡片却在放这首的歌词和进度条，
  /// 那是纯粹的错误信息。暂停时仍然要显示（停在半首歌上很正常）。
  final bool isCurrentTrack;

  /// 换一首按钮回调。为 null 时不显示刷新按钮。
  final VoidCallback? onRefresh;

  /// 点封面的回调：播放中是「下一曲」，漫游态是「换一首推荐」。
  ///
  /// 判断放在调用方（首页），这张卡只管把点击转出去 —— 它不知道
  /// hero 现在展示的是当前播放还是漫游推荐。
  final VoidCallback? onArtworkTap;

  /// 播放按钮长按：正在播时为「上一曲」。换一首走封面点按 / 右上角刷新。
  final VoidCallback? onPrevious;

  /// 自定义宽高比（宽/高）。默认按设备自适应：
  /// TV/平板 12:5、手机 16:9。调用方（如大屏首页布局）可传更扁的值
  /// 让 Banner 变矮变长方形，避免占满整屏。
  final double? aspectRatio;

  /// 固定高度模式：与 [aspectRatio] 二选一。传值时 Banner 用固定高度
  /// （如与右侧四宫格等高），不随宽度按比例缩放。
  final double? height;

  const HomeHeroBanner({
    super.key,
    required this.song,
    required this.onPlay,
    this.isPlaying = false,
    this.isCurrentTrack = false,
    this.label = '漫游 · 随心听',
    this.onRefresh,
    this.onArtworkTap,
    this.onPrevious,
    this.aspectRatio,
    this.height,
  });

  @override
  Widget build(BuildContext context) {
    // 手机端用紧凑横向卡片（大屏仍用全出血大图：横向空间够，大图才成立）。
    if (!AppLayoutSettings.tvMode.value &&
        !AppLayoutSettings.effectiveTabletMode) {
      return _buildCompact(context);
    }
    final theme = Theme.of(context);
    final coverId = song?.coverId;
    // TV 端：16:9 全宽卡在横屏下会占满整屏。改 12:5 并限制最大宽度，
    // 让 Banner 仍是大视觉但不再"漫游区几乎全屏"；整卡可聚焦，Enter 即播放。
    // 平板（非 TV）：同样限制宽度并居中，避免横屏下占满整屏高度。
    final isTv = AppLayoutSettings.tvMode.value;
    final isTablet = AppLayoutSettings.effectiveTabletMode && !isTv;
    final useLarge = isTv || isTablet;
    final bannerStack = Stack(
      fit: StackFit.expand,
      children: [
        // 封面铺满
        if (coverId != null && coverId.isNotEmpty)
          CachedNetworkImage(
            imageUrl: _heroCoverUrl(coverId, song),
            httpHeaders: _heroCoverHeaders(coverId),
            fit: BoxFit.cover,
            placeholder: (_, _) => _HeroFallback(song: song),
            errorWidget: (_, _, _) => _HeroFallback(song: song),
          )
        else
          _HeroFallback(song: song),

        // 底部渐变遮罩
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.black54, Colors.black87],
              stops: [0.45, 0.8, 1.0],
            ),
          ),
        ),

        // 左上角标签
        Positioned(
          left: 16,
          top: 14,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.32),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.25),
                width: 0.6,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.auto_awesome_rounded,
                  size: 13,
                  color: Colors.white.withValues(alpha: 0.9),
                ),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: Colors.white.withValues(alpha: 0.92),
                  ),
                ),
              ],
            ),
          ),
        ),

        // 右上角换一首按钮
        if (onRefresh != null)
          Positioned(
            right: 12,
            top: 12,
            child: _TvRefreshButton(onRefresh: onRefresh!),
          ),

        // 左下角：歌名 + 歌手
        Positioned(
          left: 16,
          right: 16,
          bottom: 14,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      song?.title ?? '随机播放',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      song?.artistDisplayName ?? '今天想听点什么',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.white.withValues(alpha: 0.75),
                      ),
                    ),
                  ],
                ),
              ),
              // 大播放按钮
              _TvPlayButton(
                onPlay: onPlay,
                isPlaying: isPlaying,
                primary: theme.colorScheme.primary,
              ),
            ],
          ),
        ),
      ],
    );
    final Widget banner = ClipRRect(
      borderRadius: BorderRadius.circular(isTv ? 28 : 24),
      child: height != null
          ? SizedBox(height: height, child: bannerStack)
          : AspectRatio(
              aspectRatio: aspectRatio ?? (useLarge ? 12 / 5 : 16 / 9),
              child: bannerStack,
            ),
    );

    if (!useLarge) return banner;
    // 自定义 aspectRatio / height（大屏首页布局）→ 直接通栏全宽，不限制宽度居中。
    if (aspectRatio != null || height != null) {
      if (isTv) {
        return TvFocusable(
          borderRadius: BorderRadius.circular(28),
          onActivate: onPlay,
          child: banner,
        );
      }
      return banner;
    }
    // TV/平板大屏：限制最大宽度避免全屏占比，居中显示。
    // TV 额外包 TvFocusable（遥控器整卡可聚焦，Enter 即播放）。
    final centered = Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: isTv ? 960 : 720),
        child: isTv
            ? TvFocusable(
                borderRadius: BorderRadius.circular(28),
                onActivate: onPlay,
                child: banner,
              )
            : banner,
      ),
    );
    return centered;
  }

  /// 紧凑横向卡片（手机端默认）：左侧小封面 + 歌名/歌手 + 右侧雷达按钮。
  ///
  /// 取代原先 16:9 的全出血大图 —— 大图把首页第一屏占掉近一半，下面的
  /// 快捷入口和列表都被挤到折叠线以下。
  Widget _buildCompact(BuildContext context) {
    return _CompactHeroCard(
      song: song,
      onPlay: onPlay,
      onRefresh: onRefresh,
      onArtworkTap: onArtworkTap,
      onPrevious: onPrevious,
      isPlaying: isPlaying,
      isCurrentTrack: isCurrentTrack,
    );
  }
}

/// 手机端漫游卡。
///
/// 有状态是因为两件事都得跟着歌走：卡片底色取自当前封面的主色调，
/// 播放时还有一道掠光左右来回扫。
class _CompactHeroCard extends StatefulWidget {
  const _CompactHeroCard({
    required this.song,
    required this.onPlay,
    required this.onRefresh,
    required this.isPlaying,
    required this.isCurrentTrack,
    this.onArtworkTap,
    this.onPrevious,
  });

  final SongEntity? song;
  final VoidCallback onPlay;
  final VoidCallback? onRefresh;
  final VoidCallback? onArtworkTap;
  final VoidCallback? onPrevious;
  final bool isPlaying;
  final bool isCurrentTrack;

  @override
  State<_CompactHeroCard> createState() => _CompactHeroCardState();
}

class _CompactHeroCardState extends State<_CompactHeroCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _sweep = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 4200),
  );

  /// 已经发起过取色的封面，避免重复发起。
  ///
  /// 这里**不持有 Future**。先后试过 `await` + setState 和 FutureBuilder，
  /// 两条都是同一个症状：`[CoverColor] 取色成功` 打得出来，widget 这边却
  /// 永远收不到（FutureBuilder 的 snapshot 一直停在 waiting）。那条通知链
  /// 不可靠，改成「发起是一回事，读值是另一回事」：取色只管把结果写进
  /// CoverDominantColor 的缓存并自增 revision，这里监听 revision、同步读缓存。
  String? _tintCoverId;

  @override
  void initState() {
    super.initState();
    _syncTintFuture();
    _sweep.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant _CompactHeroCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.song?.coverId != oldWidget.song?.coverId) _syncTintFuture();
  }

  @override
  void dispose() {
    _sweep.dispose();
    super.dispose();
  }

  /// 封面变了就发起一次取色。结果不在这里接，靠 revision 通知。
  void _syncTintFuture() {
    final coverId = widget.song?.coverId;
    if (coverId == null || coverId.isEmpty) {
      _tintCoverId = null;
      return;
    }
    if (_tintCoverId == coverId) return;
    _tintCoverId = coverId;
    if (CoverDominantColor.cached(coverId) != null) return;
    unawaited(CoverDominantColor.resolve(coverId));
  }

  /// 把主色收进一个适合当底色的明度区间。
  ///
  /// 取色走 ColorScheme.fromImageProvider，出来的已经是量化过的主色、不是
  /// 灰扑扑的平均色，所以只需要压明度，不用再硬拉饱和度。
  static Color _vivid(Color c) {
    final hsl = HSLColor.fromColor(c);
    return hsl
        .withSaturation(hsl.saturation.clamp(0.30, 0.90))
        .withLightness(hsl.lightness.clamp(0.36, 0.60))
        .toColor();
  }

  /// 卡片底色的两个端点。
  ///
  /// 封面主色不能直接铺：浅色主题下容易糊成一团，深色下又会把标题吃掉。
  /// 压进表面色里薄薄一层，明暗两套主题都还读得动。
  (Color, Color) _cardColors(ColorScheme scheme, bool isDark, Color? raw) {
    if (raw == null) {
      return (
        scheme.surfaceContainerHighest,
        Color.alphaBlend(
          scheme.primary.withValues(alpha: 0.10),
          scheme.surfaceContainerHigh,
        ),
      );
    }
    final tint = _vivid(raw);
    // 强度取在「一眼看得出、又不至于盖过标题」之间。
    return (
      Color.alphaBlend(
        tint.withValues(alpha: isDark ? 0.58 : 0.44),
        scheme.surfaceContainerHighest,
      ),
      Color.alphaBlend(
        tint.withValues(alpha: isDark ? 0.26 : 0.18),
        scheme.surfaceContainerHigh,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    // build 里再同步一次。_syncTintFuture 是幂等的（封面没变就直接返回），
    // 但放在这里能兜住 initState / didUpdateWidget 漏掉的情况 —— 现在的现象
    // 正是「取色成功了，FutureBuilder 却一直拿不到值」，最像的就是那个
    // Future 压根没挂上去。
    _syncTintFuture();
    final song = widget.song;
    final coverId = song?.coverId;

    return ValueListenableBuilder<int>(
      valueListenable: CoverDominantColor.revision,
      builder: (context, _, _) {
        // 同步读缓存：取色成功时缓存已经写好，revision 只是「该重画了」的信号。
        final raw = coverId == null ? null : CoverDominantColor.cached(coverId);
        final (top, bottom) = _cardColors(scheme, isDark, raw);
        return _buildCard(
          scheme: scheme,
          isDark: isDark,
          song: song,
          coverId: coverId,
          top: top,
          bottom: bottom,
        );
      },
    );
  }

  /// 副标题行：正在播这首时显示实时歌词，否则显示歌手。
  ///
  /// 三重兜底，缺一不可 —— 卡片只有 96 高，这行必须**永远有内容**，
  /// 空一行比显示歌手更糟：
  ///   1. 不是当前这首 → 歌手（你在听别的歌，显示这首的歌词是错的）
  ///   2. 是当前这首但没有歌词（纯音乐 / 没搜到）→ 歌手
  ///   3. 有歌词但当前时刻是空行（前奏 / 间奏）→ 歌手
  Widget _buildSubtitle(ColorScheme scheme, SongEntity? song) {
    final fallback = song?.artistDisplayName ?? '今天想听点什么';
    if (!widget.isCurrentTrack) return _subtitleText(scheme, fallback, false);
    return ValueListenableBuilder<String?>(
      valueListenable: LyricsService.instance.currentLineText,
      builder: (context, line, _) {
        final text = (line == null || line.trim().isEmpty) ? null : line.trim();
        return _subtitleText(scheme, text ?? fallback, text != null);
      },
    );
  }

  Widget _subtitleText(ColorScheme scheme, String text, bool isLyric) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 13,
        // 歌词比歌手名重要一点，给它主色和稍重的字重，一眼能分出这行是什么。
        fontWeight: isLyric ? FontWeight.w600 : FontWeight.w400,
        color: isLyric ? scheme.onSurface : scheme.onSurfaceVariant,
      ),
    );
  }

  /// 围着播放按钮的进度环。只在播这首时出现。
  ///
  /// 选圆环而不是「封面圆角框描边」：圆角矩形的描边进度得自写 CustomPainter
  /// （算圆角弧长、按比例截断路径），而底栏的迷你播放器早就用同样的圆环了，
  /// 形态是验证过的。[size] 要比按钮本身大一点，环才不会压在按钮边上。
  Widget _buildProgressRing(ColorScheme scheme, double size) {
    if (!widget.isCurrentTrack) return const SizedBox.shrink();
    return ValueListenableBuilder<PlaybackSnapshot>(
      valueListenable: PlayerService.instance.snapshot,
      builder: (context, snap, _) {
        final total = snap.duration?.inMilliseconds ?? 0;
        // 时长还没拿到时不画：画个 value=0 的环会先闪一下再跳。
        if (total <= 0) return const SizedBox.shrink();
        final ratio = (snap.position.inMilliseconds / total).clamp(0.0, 1.0);
        return SizedBox(
          width: size,
          height: size,
          child: CircularProgressIndicator(
            value: ratio,
            strokeWidth: 2,
            backgroundColor: scheme.onSurface.withValues(alpha: 0.12),
            color: scheme.primary,
            strokeCap: StrokeCap.round,
          ),
        );
      },
    );
  }

  Widget _buildCard({
    required ColorScheme scheme,
    required bool isDark,
    required SongEntity? song,
    required String? coverId,
    required Color top,
    required Color bottom,
  }) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [top, bottom],
                ),
              ),
            ),
          ),
          // 掠光。播放时明显一些，不播时留一道很淡的 —— 全关掉的话卡片
          // 会显得是张死图，也没法一眼确认这层生效了没有。
          Positioned.fill(child: IgnorePointer(child: _buildSweep(isDark))),
          SizedBox(
            height: 96,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  // 点封面切歌。外层还有个「点卡片进歌词页」的手势，
                  // 手势竞技场里内层先赢，不会打架。
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.onArtworkTap,
                    child: _HomeHeroDisc(
                      song: song,
                      coverId: coverId,
                      size: 68,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          song?.title ?? '随机播放',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.2,
                            color: scheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 4),
                        _buildSubtitle(scheme, song),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 点击 = 播放/暂停；长按 = 上一曲（下一曲点封面）。
                  // 不传 onRefresh，避免 RadarPlayButton 在播时点击变成换一首。
                  SizedBox(
                    width: 56,
                    height: 56,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        IgnorePointer(child: _buildProgressRing(scheme, 56)),
                        RadarPlayButton(
                          isPlaying: widget.isPlaying,
                          onPlay: widget.onPlay,
                          onLongPress: widget.onPrevious,
                          semanticsLabel: widget.isPlaying ? '暂停' : '播放',
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 一道比卡片窄的高光斜带，左右来回掠过。
  Widget _buildSweep(bool isDark) {
    return AnimatedBuilder(
      animation: _sweep,
      builder: (context, _) {
        final t = Curves.easeInOut.transform(_sweep.value);
        final x = -1.4 + t * 2.8;
        final peak = widget.isPlaying
            ? (isDark ? 0.24 : 0.40)
            : (isDark ? 0.10 : 0.18);
        return DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment(x - 0.55, -1),
              end: Alignment(x + 0.55, 1),
              colors: [
                Colors.white.withValues(alpha: 0),
                Colors.white.withValues(alpha: peak),
                Colors.white.withValues(alpha: 0),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 首页 hero 的小 CD 封面：正圆、中心镂空小孔 + 轮毂浅环、播放时转起来。
///
/// 照播放页 CD 同款盘面细节（中心孔 + 轮毂 + 外沿发丝），只是去掉了弧面反光。
/// 边缘是干净的正圆，不做透明渐变。播放时 12 秒一圈，暂停停在当前角度。
class _HomeHeroDisc extends StatefulWidget {
  final SongEntity? song;
  final double size;
  final String? coverId;

  const _HomeHeroDisc({required this.song, required this.size, this.coverId});

  @override
  State<_HomeHeroDisc> createState() => _HomeHeroDiscState();
}

class _HomeHeroDiscState extends State<_HomeHeroDisc>
    with SingleTickerProviderStateMixin {
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 12),
  );
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    PlayerService.instance.isPlaying.addListener(_syncSpin);
    _syncSpin();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    _syncSpin();
  }

  void _syncSpin() {
    final playing = PlayerService.instance.isPlaying.value;
    if (playing && !_reduceMotion) {
      if (!_spin.isAnimating) _spin.repeat();
    } else {
      _spin.stop(); // 停在当前角度，不回弹。
    }
  }

  @override
  void dispose() {
    PlayerService.instance.isPlaying.removeListener(_syncSpin);
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final coverId = widget.coverId;
    final song = widget.song;
    final art = (coverId != null && coverId.isNotEmpty)
        ? CachedNetworkImage(
            imageUrl: _heroCoverUrl(coverId, song),
            httpHeaders: _heroCoverHeaders(coverId),
            fit: BoxFit.cover,
            placeholder: (_, _) => _HeroFallback(song: song),
            errorWidget: (_, _, _) => _HeroFallback(song: song),
          )
        : _HeroFallback(song: song);
    // 照播放页 CD：外圆 + 中心孔镂空（圆环裁切），轮毂与发丝画在 foreground、
    // 不跟着封面转。边缘是干净的正圆，不做径向渐变（渐变会把边缘糊掉）。
    return RotationTransition(
      turns: _spin,
      child: CustomPaint(
        foregroundPainter: const _HeroCdSurfacePainter(),
        child: ClipPath(
          clipper: const _HeroDiscClipper(holeRatio: 0.125),
          child: SizedBox(width: widget.size, height: widget.size, child: art),
        ),
      ),
    );
  }
}

/// 首页 CD 的盘面细节（照播放页 `_CdSurfacePainter` 精简）：
/// 轮毂浅色环 + 中心孔内壁暗边 + 外沿发丝。不画弧面反光——68px 太小看不清。
class _HeroCdSurfacePainter extends CustomPainter {
  const _HeroCdSurfacePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final r = size.shortestSide / 2;
    final c = Offset(size.width / 2, size.height / 2);

    // 轮毂：中心孔到夹持区之间，压一层浅色让它和印刷面区分开。
    final hub = Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(Rect.fromCircle(center: c, radius: r * 0.27))
      ..addOval(Rect.fromCircle(center: c, radius: r * 0.125));
    canvas.drawPath(hub, Paint()..color = Colors.white.withValues(alpha: 0.30));

    final hairline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;

    // 外沿发丝描边，把封面从背景里抬起来。
    canvas.drawCircle(
      c,
      r - 0.5,
      hairline..color = Colors.white.withValues(alpha: 0.28),
    );
    // 孔内壁暗边，孔才有厚度。
    canvas.drawCircle(
      c,
      r * 0.125,
      hairline..color = Colors.black.withValues(alpha: 0.45),
    );
    // 轮毂外沿暗边。
    canvas.drawCircle(
      c,
      r * 0.27,
      hairline..color = Colors.black.withValues(alpha: 0.22),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// 外圆减中心孔的圆环裁切，中心孔真镂空（能透出卡片底色）。
class _HeroDiscClipper extends CustomClipper<Path> {
  final double holeRatio;

  const _HeroDiscClipper({required this.holeRatio});

  @override
  Path getClip(Size size) {
    final r = size.shortestSide / 2;
    final c = Offset(size.width / 2, size.height / 2);
    return Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(Rect.fromCircle(center: c, radius: r))
      ..addOval(Rect.fromCircle(center: c, radius: r * holeRatio));
  }

  @override
  bool shouldReclip(covariant _HeroDiscClipper oldClipper) =>
      oldClipper.holeRatio != holeRatio;
}

class _TvPlayButton extends StatelessWidget {
  final VoidCallback onPlay;
  final bool isPlaying;
  final Color primary;

  const _TvPlayButton({
    required this.onPlay,
    required this.isPlaying,
    required this.primary,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 56,
      height: 56,
      decoration: BoxDecoration(
        color: Colors.white,
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.25),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPlay,
          child: Icon(
            isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
            color: primary,
            size: 36,
          ),
        ),
      ),
    );
  }
}

/// 换一首按钮：同样可聚焦（圆形 Material）。
class _TvRefreshButton extends StatelessWidget {
  final VoidCallback onRefresh;

  const _TvRefreshButton({required this.onRefresh});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withValues(alpha: 0.32),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onRefresh,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Icon(
            Icons.refresh_rounded,
            size: 20,
            color: Colors.white.withValues(alpha: 0.9),
          ),
        ),
      ),
    );
  }
}

/// 无封面/加载失败时的占位：主题色渐变 + 音乐图标
class _HeroFallback extends StatelessWidget {
  final SongEntity? song;

  const _HeroFallback({required this.song});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            scheme.primary.withValues(alpha: 0.85),
            scheme.primary.withValues(alpha: 0.55),
            scheme.secondary.withValues(alpha: 0.5),
          ],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.music_note_rounded,
          size: 64,
          color: Colors.white.withValues(alpha: 0.85),
        ),
      ),
    );
  }
}

/// 漫游卡右侧的雷达按钮。
///
/// 静止时是个 `((·))`，播放时一圈圈向外扩散。点击语义随状态变：没在播就
/// 播这首，正在播就换一首 —— 所以它一个顶掉了原来「刷新 + 播放」两个按钮。
