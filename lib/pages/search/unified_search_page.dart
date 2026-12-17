import 'package:flutter/material.dart';

import '../../app/services/player_service.dart';
import '../../app/services/source/music_source.dart';
import '../../app/services/source/music_source_registry.dart';
import '../../app/state/song_state.dart';
import '../../app/theme/app_styles.dart';
import '../../components/index.dart';
import '../home/home_source_switcher.dart';
import '../songs/song_detail_sheet.dart';
import 'search_empty_art.dart';

/// 底部导航第 3 项「搜索」：一个搜索框 + 一排平台。
///
/// 点哪个平台就搜哪个平台的结果，轻点播放、长按下载。搜索用的源是这一页
/// **自己**选的，不改全局「当前音乐源」—— 找一首歌不该顺手把首页也换掉。
///
/// 之前搜索入口按源分流（飞牛一页、网易云一页、其它源共用一页），换源后
/// 搜索得先回首页换源，且各页排版还不一样。合流成这一页：源在页内选。
class UnifiedSearchPage extends StatefulWidget {
  const UnifiedSearchPage({
    super.key,
    this.embedded = false,
    this.initialQuery,
  });

  /// 作为底部导航的「搜索」页使用时置 true：挂底栏、别自己加返回键。
  final bool embedded;

  /// 打开即以该关键词搜一次（从详情面板点歌手 / 专辑跳来时用）。
  final String? initialQuery;

  @override
  State<UnifiedSearchPage> createState() => _UnifiedSearchPageState();
}

class _UnifiedSearchPageState extends State<UnifiedSearchPage> {
  final TextEditingController _controller = TextEditingController();
  final PlayerService _player = PlayerService.instance;

  /// 本页搜索用的源。默认跟着全局当前源走，之后只在本页生效。
  late MusicSource _source;

  List<SongEntity> _results = const [];
  bool _searching = false;
  bool _preparing = false;

  /// 最近一次真正发出去的关键词。空态要区分「还没搜」和「搜了没结果」。
  String _submitted = '';

  /// 每次搜索自增：只有最后一次发起的搜索允许写回结果，避免连点平台时
  /// 先发的慢请求盖掉后发的快请求。
  int _searchToken = 0;

  @override
  void initState() {
    super.initState();
    _source = MusicSourceRegistry.instance.current.value;
    final q = widget.initialQuery?.trim();
    if (q != null && q.isNotEmpty) {
      _controller.text = q;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _runSearch();
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _runSearch() async {
    final keyword = _controller.text.trim();
    if (keyword.isEmpty) {
      setState(() {
        _results = const [];
        _submitted = '';
        _searching = false;
      });
      return;
    }
    final token = ++_searchToken;
    final source = _source;
    setState(() {
      _searching = true;
      _submitted = keyword;
    });
    try {
      final songs = await source.search(keyword, limit: 50);
      if (!mounted || token != _searchToken) return;
      setState(() {
        _results = songs;
        _searching = false;
      });
    } catch (_) {
      if (!mounted || token != _searchToken) return;
      setState(() {
        _results = const [];
        _searching = false;
      });
    }
  }

  /// 换平台：清掉上一个源的结果，关键词还在就立刻拿新源再搜一次。
  void _selectSource(MusicSource source) {
    if (source.id == _source.id) return;
    setState(() {
      _source = source;
      _results = const [];
      _submitted = '';
      _searching = false;
    });
    _searchToken++;
    if (_controller.text.trim().isNotEmpty) _runSearch();
  }

  /// 后台每批为多少首歌预取地址。只用在起播之后。
  static const int _backgroundBatch = 10;

  Future<void> _play(int index) async {
    if (_preparing) return;
    final tapped = _results[index];
    final source = _source;
    setState(() => _preparing = true);
    List<SongEntity> queue;
    try {
      // 只同步解点中的那一首：整页几十首一起解，没有会员的账号每首都得
      // 过一遍公益源，点一下要等半分钟。播放器本来就逐首按需解地址。
      queue = await source.prepareQueue([tapped]);
    } finally {
      if (mounted) setState(() => _preparing = false);
    }
    if (!mounted) return;
    if (queue.isEmpty) {
      AppToast.showGlobal('这首取不到播放地址', type: ToastType.error);
      return;
    }
    var offset = index + 1;
    Future<List<SongEntity>> nextBatch() async {
      if (offset >= _results.length) return const <SongEntity>[];
      final next = _results.skip(offset).take(_backgroundBatch).toList();
      offset += _backgroundBatch;
      // 不预解析：空壳的地址全部来自用户导入的 LX 脚本，脚本上游
      // （ikun / 聆澜等）有严格限流和额度，提前解会把额度耗光，
      // 真正切到下一首时反而没额度可用。播放器本来就逐首按需解址。
      return next;
    }

    await _player.playQueueFilledToLimit(
      queue,
      0,
      fetchMore: (_) => nextBatch(),
    );
    // 续接器要挂在上面那句之后：playQueue 内部会先清空它。
    _player.queueExtender = nextBatch;
  }

  /// 长按 → 与歌曲页同款面板（下一首播放 / 添加到歌单 / 下载到本地 等）。
  void _showSongDetail(SongEntity song) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => SongDetailSheet(
        song: song,
        onUpdated: (updated) {
          final i = _results.indexWhere((s) => s.id == updated.id);
          if (i < 0 || !mounted) return;
          final next = List<SongEntity>.of(_results);
          next[i] = updated;
          setState(() => _results = next);
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AppNavigationModeBuilder(
      builder: (context, useBottomNavigation) {
        final canPop = !widget.embedded && Navigator.of(context).canPop();
        final body = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(context, canPop: canPop),
            _buildSearchField(context),
            _buildSourceTabs(context),
            if (_preparing) const LinearProgressIndicator(minHeight: 2),
            Expanded(child: _buildBody(context)),
          ],
        );
        return AppPageScaffold(
          bottomNavIndex: widget.embedded && useBottomNavigation ? 2 : null,
          onBottomNavTap: widget.embedded && useBottomNavigation
              ? (index) => navigateToPrimaryDestination(context, index)
              : null,
          body: body,
        );
      },
    );
  }

  Widget _buildHeader(BuildContext context, {required bool canPop}) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(22, 4, 22, 0),
      child: Row(
        children: [
          if (canPop)
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: IconButton(
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 19),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                color: theme.colorScheme.onSurface,
                tooltip: '返回',
              ),
            ),
          Text(
            '搜你想听',
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.4,
              // 不抢眼：比正文重一点、比页面标题轻一档。
              color: theme.colorScheme.onSurface.withValues(alpha: 0.85),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchField(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    // 两头的底用**实色**画：面板色本身可能是半透明的（开了面板模糊就只剩
    // 6% 白），再往上叠一层半透明就会在接缝处叠出第二档颜色，看着像多出
    // 一截。先把面板色合到 surface 上取实色，再压一层浅灰，得到一块不透明
    // 的底，跟输入框底色只差一档，透不出第三层。
    final fieldBase = Color.alphaBlend(theme.appPanelColor, scheme.surface);
    final capColor = Color.alphaBlend(
      scheme.onSurface.withValues(alpha: 0.06),
      fieldBase,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
      child: Container(
        height: 52,
        // 两头各一块和输入框等高的深色底（见 _SearchEndCap），中间直接是
        // 输入区：两块底一样大、图标各居其中，左右完全对称；两块的圆角交给
        // 外层裁，自动跟着输入框的外形走。
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: fieldBase,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          children: [
            _SearchEndCap(icon: Icons.search_rounded, color: capColor),
            Expanded(
              child: TextField(
                controller: _controller,
                textInputAction: TextInputAction.search,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _runSearch(),
                style: TextStyle(fontSize: 15, color: scheme.onSurface),
                cursorColor: scheme.primary,
                cursorWidth: 1.6,
                // 框里不放任何提示文字，靠上面的大标题和下面的平台行表达用途。
                decoration: const InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  // 文字离左边那块底 12，不留会顶到边上。
                  contentPadding: EdgeInsets.fromLTRB(12, 15, 12, 15),
                ),
              ),
            ),
            _buildSubmitButton(context, capColor),
          ],
        ),
      ),
    );
  }

  /// 右箭头：和左边放大镜同一块底、同一个尺寸，点一下就搜。
  Widget _buildSubmitButton(BuildContext context, Color capColor) {
    return _SearchEndCap(
      icon: Icons.arrow_forward_rounded,
      color: capColor,
      onTap: _runSearch,
    );
  }

  /// 一排平台，纯文字 + 选中项下划线。飞牛是自己曲库，排在最后。
  Widget _buildSourceTabs(BuildContext context) {
    final all = MusicSourceRegistry.all;
    final sources = [
      ...all.where((s) => s.id != 'feiniu'),
      ...all.where((s) => s.id == 'feiniu'),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
      child: Row(
        children: [
          for (final source in sources)
            Expanded(
              child: _SourceTab(
                label: HomeSourceSwitcher.shortName(source.label),
                selected: source.id == _source.id,
                onTap: () => _selectSource(source),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    if (_searching && _results.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_results.isEmpty) {
      return _buildEmpty(theme);
    }
    // 行外观交给 AppContentRow：跟着「内容边框」设置走 —— 逐行卡片就是
    // 歌曲页那种一行一个圆角框，整块描边则用内缩分隔线。
    return ListView.builder(
      // 左右 16：跟底部播放条、底栏同一条边线，卡片不会比播放条宽出去。
      padding: EdgeInsets.fromLTRB(
        16,
        6,
        16,
        AppPageScaffold.scrollableBottomPadding(context),
      ),
      itemCount: _results.length,
      addAutomaticKeepAlives: false,
      itemBuilder: (context, index) => _buildRow(context, index),
    );
  }

  Widget _buildRow(BuildContext context, int index) {
    final scheme = Theme.of(context).colorScheme;
    final song = _results[index];
    return AppContentRow(
      isLast: index == _results.length - 1,
      horizontalInset: 6,
      child: AppListTile(
        leading: ArtworkWidget(song: song, size: 46, borderRadius: 10),
        titleWidget: Row(
          children: [
            Flexible(
              child: Text(
                song.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ),
            if (song.isVip) ...[const SizedBox(width: 6), const VipBadge()],
          ],
        ),
        subtitle: song.artistDisplayName,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SongDownloadProgress(songId: song.id),
            GestureDetector(
              onTap: () => _showSongDetail(song),
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                child: Icon(
                  Icons.more_vert_rounded,
                  size: 20,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.5),
                ),
              ),
            ),
          ],
        ),
        onTap: () => _play(index),
        onLongPress: () => _showSongDetail(song),
      ),
    );
  }

  Widget _buildEmpty(ThemeData theme) {
    final scheme = theme.colorScheme;
    final noResult = _submitted.isNotEmpty && !_searching;
    return Center(
      child: Padding(
        padding: const EdgeInsets.only(left: 30, right: 30, bottom: 54),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SearchEmptyArt(size: 192),
            const SizedBox(height: 18),
            Text(
              noResult ? '没搜到「$_submitted」' : '输入关键词，搜你想听的',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.2,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 9),
            Text(
              noResult ? '换个平台或换个关键词试试' : '支持全平台无缝检索 · 畅享好音乐',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                letterSpacing: 0.4,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 搜索框两端的「深色底」：和输入框等高、同宽的实色块，图标居中。
///
/// 不是套在图标外面的小方块 —— 要的是整条边上一块和框一样高的底，两头
/// 尺寸一致，箭头和放大镜各自居中，看上去才对称。
class _SearchEndCap extends StatelessWidget {
  const _SearchEndCap({required this.icon, required this.color, this.onTap});

  final IconData icon;

  /// 实色底：不要传半透明色，否则和输入框的底色叠在一起会多出一档。
  final Color color;
  final VoidCallback? onTap;

  static const double width = 52;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final cap = Container(
      width: width,
      height: double.infinity,
      alignment: Alignment.center,
      color: color,
      child: Icon(
        icon,
        size: 20,
        color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
      ),
    );
    if (onTap == null) return cap;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: cap,
    );
  }
}

/// 一个平台标签：文字 + 选中时的短横线。
class _SourceTab extends StatelessWidget {
  const _SourceTab({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 11),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14.5,
                letterSpacing: 0.2,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
                color: selected
                    ? scheme.onSurface
                    : scheme.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(height: 6),
            AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              width: 18,
              height: 3,
              decoration: BoxDecoration(
                color: selected ? scheme.onSurface : Colors.transparent,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
