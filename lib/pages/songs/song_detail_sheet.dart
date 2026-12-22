import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../app/navigator_key.dart';
import '../../app/router/app_page_route.dart';
import '../../app/services/download/download_service.dart';
import '../../app/services/feiniu/api_client.dart';
import '../../app/services/feiniu/transcode_service.dart';
import '../../app/services/song_actions_service.dart';
import '../../app/services/stream_spec.dart';
import '../../app/state/song_source.dart';
import '../../app/services/player/player_engine.dart';
import '../../app/services/player_service.dart';
import '../../app/state/settings_state.dart';
import '../../app/state/song_state.dart';
import '../../components/common/app_list_tile.dart';
import '../../components/common/artwork_widget.dart';
import '../../components/feedback/app_toast.dart';
import '../library/library_detail_pages.dart';
import '../library/playlists_page.dart';
import '../search/source_search_page.dart';
import 'song_edit_page.dart';

class SongDetailSheet extends StatefulWidget {
  final SongEntity song;
  final ValueChanged<SongEntity>? onUpdated;
  final ValueChanged<String>? onOpenArtist;
  final ValueChanged<String>? onOpenAlbum;
  final VoidCallback? onOpenPlayerAppearanceSettings;

  /// 额外操作项（如「移出最近播放」），渲染在「添加到歌单」之后。
  /// 由调用方决定是否传，避免所有入口都显示。
  final List<AppListTile>? extraActions;

  /// 是否显示播放控制（音量 / 倍速 / 解码器）。
  ///
  /// 这些选项只在**播放器界面**打开本面板时显示（右下角「⋯」、海报模式
  /// 「更多」），其余入口（列表/搜索/收藏等）打开的是「歌曲信息 + 管理」面板，
  /// 不显示播放控制。默认 false。
  final bool showPlayerControls;

  const SongDetailSheet({
    super.key,
    required this.song,
    this.onUpdated,
    this.onOpenArtist,
    this.onOpenAlbum,
    this.onOpenPlayerAppearanceSettings,
    this.extraActions,
    this.showPlayerControls = false,
  });

  @override
  State<SongDetailSheet> createState() => _SongDetailSheetState();
}

class _SongDetailSheetState extends State<SongDetailSheet> {
  bool _isFavorite = false;
  bool _loadingFavorite = true;

  /// 在线歌的真实音频规格（「FLAC · 32.4MB · 约 960kbps」）。只在播放页「更多」
  /// 或这首已经下载到本地时才去探 —— 列表里随手点开别的歌不发请求。
  /// null 表示不显示这一行；'' 表示正在检测。
  String? _onlineSpec;

  bool get _wantsOnlineSpec =>
      StreamSpec.isOnline(widget.song) &&
      (widget.showPlayerControls ||
          DownloadService.instance.localFileFor(widget.song.id) != null);

  /// 只在 initState 里调：先直接标成「检测中」（initState 里不能 setState）。
  Future<void> _loadOnlineSpec() async {
    _onlineSpec = '';
    final spec = await StreamSpec.describe(widget.song);
    if (mounted) setState(() => _onlineSpec = spec ?? '取不到');
  }

  @override
  void initState() {
    super.initState();
    // 模态底部面板打开：平板/TV/Windows 外壳据此隐藏迷你播放器
    // （外壳在 Navigator 外，sheet 盖不住它，会挡住 sheet 底部按钮）。
    // 延迟到帧后置位：本 initState 可能在 build 阶段（sheet 动画/通知重建
    // 中）执行，同步通知外壳 ValueListenableBuilder 会触发
    // "setState during build"。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) AppLayoutSettings.modalSheetActive.value = true;
    });
    AppPlaybackVolumeSettings.ensureLoaded();
    AppPlaybackSpeedSettings.ensureLoaded();
    _loadFavoriteState();
    if (_wantsOnlineSpec) _loadOnlineSpec();
  }

  @override
  void dispose() {
    // 帧后复位：dispose 常在 widget tree 锁定期（sheet 关闭动画）执行，
    // 同步 notify 祖先会触发 "setState when widget tree was locked"。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      AppLayoutSettings.modalSheetActive.value = false;
    });
    super.dispose();
  }

  Future<void> _loadFavoriteState() async {
    try {
      // 按来源取收藏态：飞牛查 NAS，网易/酷狗/QQ 各回各家（见 SongActionsService）。
      final isFav = await SongActionsService.instance.isFavorite(widget.song);
      if (!mounted) return;
      setState(() {
        _isFavorite = isFav;
        _loadingFavorite = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingFavorite = false);
    }
  }

  Future<void> _toggleFavorite() async {
    if (_loadingFavorite) return;
    final next = !_isFavorite;
    try {
      // 以前这里**一律**把 song.id 当飞牛 trackGUID 发给 NAS，在线音源的歌
      // （id 带 kg:/ne:/qq: 前缀）必然失败 → 恒提示「操作失败」。
      // 现在按来源分发，且失败原因如实透出（没登录 / 该源还不支持）。
      await SongActionsService.instance.setFavorite(widget.song, next);
      if (!mounted) return;
      setState(() => _isFavorite = next);
      AppToast.show(context, next ? '已收藏' : '已取消收藏');
    } catch (e) {
      if (!mounted) return;
      AppToast.show(
        context,
        SongActionsService.describeError(e),
        type: ToastType.error,
      );
    }
  }

  /// 「下载到本地」动作项。三态随 [DownloadService] 的 progress / revision
  /// 实时切换：未下载 → 下载中（带进度）→ 已下载（点击删除）。
  Widget _buildDownloadTile(SongEntity song) {
    final service = DownloadService.instance;
    return AnimatedBuilder(
      animation: Listenable.merge([service.progress, service.revision]),
      builder: (context, _) {
        if (service.isDownloaded(song.id)) {
          return AppListTile(
            leading: const Icon(Icons.download_done_rounded),
            title: '歌曲已下载',
            onTap: () => _confirmDeleteDownload(song),
          );
        }
        final progress = service.progressOf(song.id);
        if (progress != null) {
          final label = progress < 0
              ? '下载中…'
              : '下载中 ${(progress * 100).clamp(0, 100).toStringAsFixed(0)}%';
          return AppListTile(
            leading: SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                value: progress < 0 ? null : progress,
              ),
            ),
            title: label,
            onTap: null,
          );
        }
        return AppListTile(
          leading: const Icon(Icons.download_outlined),
          title: '下载到本地',
          onTap: () => _pickQualityAndDownload(song),
        );
      },
    );
  }

  /// 弹档位选择器再下载。单档位的源（飞牛/酷狗/QQ）也弹框，让用户看清将下
  /// 什么质并确认（用户 2026-10-21 要求，行为统一）。
  Future<void> _pickQualityAndDownload(SongEntity song) async {
    final service = DownloadService.instance;
    final source = SongSource.fromSongId(song.id);
    final options = service.qualityOptionsFor(source);
    // 先关掉「歌曲详情」弹窗，再弹音质选择。否则两个底部弹窗叠在一起（详情在
    // 上、音质在下、还错位），桌面上尤其难看。关掉后本 State 会卸载，所以后续
    // 用根 Navigator 的 context 弹窗、用全局 toast 报结果。
    Navigator.of(context).pop();
    final rootContext = appNavigatorKey.currentContext;
    if (rootContext == null) return;
    final picked = await showModalBottomSheet<DownloadQualityOption>(
      context: rootContext,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return Container(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: const BorderRadius.vertical(
              top: Radius.circular(20),
            ),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 10),
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: scheme.outlineVariant,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
                  child: Text(
                    '选择下载音质',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                for (final option in options)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 4,
                    ),
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(14),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(14),
                        onTap: () => Navigator.pop(ctx, option),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 12,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  option.label,
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w500,
                                    color: scheme.onSurface,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
              ],
            ),
          ),
        );
      },
    );
    if (picked == null) return;
    await _startDownload(song, picked);
  }

  Future<void> _startDownload(
    SongEntity song,
    DownloadQualityOption option,
  ) async {
    // 走全局 toast：下载前已关掉详情弹窗，本 State 多半已卸载，不能再用它的
    // context。全局 toast 挂在根 Navigator 上，不依赖本页是否还活着。
    try {
      await DownloadService.instance.download(
        song,
        qualityId: option.id,
        qualityLabel: option.label,
      );
      AppToast.showGlobal('已下载到本地');
    } catch (e) {
      AppToast.showGlobal('下载失败：$e', type: ToastType.error);
    }
  }

  Future<void> _confirmDeleteDownload(SongEntity song) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除下载'),
        content: Text('确定删除本地文件「${song.title}」？'),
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
    await DownloadService.instance.delete(song.id);
    if (!mounted) return;
    AppToast.show(context, '已删除本地文件');
  }

  /// 点击解码 tag：弹出二选一解码器选择。选定后切换当前歌曲的解码引擎并关掉
  /// 面板（重载期间避免拖其他控件）。
  Future<void> _showDecoderPicker(
    BuildContext context,
    EngineKind current,
  ) async {
    final selected = await showModalBottomSheet<EngineKind>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _DecoderPickerSheet(current: current),
    );
    if (selected == null || !mounted) return;
    final nav = Navigator.of(this.context);
    nav.pop();
    await PlayerService.instance.setDecoderEngine(selected);
  }

  /// 点击转码格式 tag：弹出「直连 / FLAC / MP3 / OPUS」四选一。选定后切换当前
  /// 歌曲的转码格式（直连=强制本曲不转码；格式=强制本曲按该格式转码，
  /// **不依赖全局「开启转码」开关**，直接请求转码地址）并关掉面板。
  Future<void> _showTranscodeFormatPicker(BuildContext context) async {
    final selected = await showModalBottomSheet<Object?>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _TranscodeFormatPickerSheet(song: widget.song),
    );
    // null = 关闭面板（未选择）
    if (selected == null || !mounted) return;
    final nav = Navigator.of(this.context);
    nav.pop();
    if (selected == _TranscodeChoice.direct) {
      await PlayerService.instance.setTranscodeDirect();
    } else {
      await PlayerService.instance.setTranscodeOverride(
        selected as TranscodeFormat,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final cardColor = theme.scaffoldBackgroundColor;
    final secondaryTextColor = isDark
        ? Colors.white70
        : const Color.fromARGB(255, 100, 100, 100);
    final song = widget.song;
    final artist = song.artistDisplayName;
    final album = song.albumDisplayName;
    final primaryArtist = song.artistDisplayName;
    // 在线源（网易/QQ/酷狗）的歌不在飞牛曲库里，点「歌手/专辑」走飞牛
    // ArtistDetailPage/AlbumDetailPage 会查到 0 首（空白页）。这类歌改成在当前源
    // 里搜索歌手名 / 歌手+专辑名。
    final isOnlineSong = SongSource.fromSongId(song.id) != SongSource.feiniu;
    final canOpenAlbum =
        song.albumGuid != null || (isOnlineSong && album.trim().isNotEmpty);

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Center(
              child: Container(
                margin: const EdgeInsets.symmetric(vertical: 12),
                width: 32,
                height: 4,
                decoration: BoxDecoration(
                  color: isDark ? Colors.grey[800] : Colors.grey[300],
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Row(
                children: [
                  // 用统一的 ArtworkWidget，不要自己拼封面地址：网易云/酷狗
                  // 这类公网源的封面是直链（coverId 里存的就是完整 URL），
                  // 原来这里无条件走 FeiNiuApiClient.coverUrl() 拼 NAS 地址、
                  // 还带上 NAS 鉴权头，结果必然 404 退占位图 —— 表现就是
                  // 「播放页点⋯，当前这首没有封面」。
                  ArtworkWidget(song: song, size: 52, borderRadius: 8),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          song.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '$artist · $album',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: secondaryTextColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    iconSize: 20,
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints.tightFor(
                      width: 34,
                      height: 34,
                    ),
                    icon: Icon(
                      _isFavorite
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      color: _isFavorite ? theme.colorScheme.error : null,
                    ),
                    onPressed: _loadingFavorite ? null : _toggleFavorite,
                  ),
                ],
              ),
            ),
            const Divider(height: 1, thickness: 0.6),
            // 播放控制（音量/倍速/解码器）：仅播放器界面打开时显示，
            // 列表/搜索等入口打开的是「歌曲信息」面板，不显示播放控制。
            if (widget.showPlayerControls) ...[
              const _AppVolumeControl(),
              const _PlaybackSpeedControl(),
            ],
            AppListTile(
              leading: const Icon(Icons.queue_play_next),
              title: '下一首播放',
              onTap: () async {
                final api = FeiNiuApiClient.instance;
                final streamUrl = api.baseUrl.isNotEmpty
                    ? '${api.baseUrl}/music/api/v1/track/stream?guid=${song.id}'
                    : song.uri;
                final playable = song.copyWith(uri: streamUrl ?? '');
                await PlayerService.instance.playNext(playable);
                if (!context.mounted) return;
                AppToast.show(context, '已添加到下一首');
                Navigator.of(context).pop();
              },
            ),
            AppListTile(
              leading: const Icon(Icons.add_to_photos_outlined),
              title: '添加到歌单',
              onTap: () async {
                await showAddToPlaylistDialog(
                  context,
                  songIds: [song.id],
                  songs: [song],
                );
                if (!context.mounted) return;
                Navigator.of(context).pop();
              },
            ),
            _buildDownloadTile(song),
            // 编辑元数据走飞牛 /track/metadata，只认飞牛曲库内的歌。在线源
            // （网易/QQ/酷狗）的歌传过去会被判 invalid arguments，直接不显示。
            if (song.source == SongSource.feiniu)
              AppListTile(
                leading: const Icon(Icons.edit_outlined),
                title: '编辑歌曲信息',
                onTap: () async {
                  final nav = Navigator.of(context);
                  nav.pop(); // 关闭详情 sheet
                  final updated = await nav.push<SongEntity>(
                    buildAppPageRoute((_) => SongEditPage(song: widget.song)),
                  );
                  if (updated != null) {
                    // 激活回调刷新列表 + 更新当前播放/队列
                    widget.onUpdated?.call(updated);
                    await PlayerService.instance.updateSongMetadata(updated);
                  }
                },
              ),
            if (widget.extraActions != null) ...widget.extraActions!,
            if (widget.onOpenPlayerAppearanceSettings != null)
              AppListTile(
                leading: const Icon(Icons.tune_rounded),
                title: '播放器样式',
                onTap: () {
                  final nav = Navigator.of(context);
                  nav.pop();
                  widget.onOpenPlayerAppearanceSettings?.call();
                },
              ),
            AppListTile(
              leading: const Icon(Icons.person),
              title: '歌手：$primaryArtist',
              onTap: () {
                final nav = Navigator.of(context);
                nav.pop();
                // 在线歌：去当前源搜索歌手名（飞牛歌手页查不到在线歌）。
                if (isOnlineSong) {
                  if (primaryArtist.trim().isNotEmpty) {
                    nav.push(
                      buildAppPageRoute(
                        (_) => SourceSearchPage(initialQuery: primaryArtist),
                      ),
                    );
                  }
                  return;
                }
                final callback = widget.onOpenArtist;
                if (callback != null) {
                  callback(primaryArtist);
                } else {
                  // 未提供回调时自行导航（默认行为，供未传回调的调用点使用）
                  final guid = song.firstArtistGuid;
                  if (guid != null) {
                    nav.push(
                      MaterialPageRoute(
                        builder: (_) => ArtistDetailPage(
                          artistName: primaryArtist,
                          artistGuid: guid,
                        ),
                      ),
                    );
                  }
                }
              },
            ),
            if (canOpenAlbum)
              AppListTile(
                leading: const Icon(Icons.album),
                title: '专辑：$album',
                onTap: () {
                  final nav = Navigator.of(context);
                  nav.pop();
                  // 在线歌：去当前源搜索「歌手 专辑」（飞牛专辑页查不到在线歌）。
                  if (isOnlineSong) {
                    final q = primaryArtist.trim().isEmpty
                        ? album
                        : '$primaryArtist $album';
                    if (q.trim().isNotEmpty) {
                      nav.push(
                        buildAppPageRoute(
                          (_) => SourceSearchPage(initialQuery: q),
                        ),
                      );
                    }
                    return;
                  }
                  final callback = widget.onOpenAlbum;
                  if (callback != null) {
                    callback(song.albumDisplayName);
                  } else {
                    // 未提供回调时自行导航（默认行为）
                    final guid = song.albumGuid;
                    if (guid != null) {
                      nav.push(
                        MaterialPageRoute(
                          builder: (_) => AlbumDetailPage(
                            albumName: song.albumDisplayName,
                            albumGuid: guid,
                          ),
                        ),
                      );
                    }
                  }
                },
              ),
            // 在线歌：audioSpec 里放的是各家的 id（QQ mediaMid 等），不是规格，
            // 只显示探出来的真实规格；飞牛歌照旧显示服务端给的规格。
            if (StreamSpec.isOnline(song)
                ? _onlineSpec != null
                : (song.audioSpec != null && song.audioSpec!.isNotEmpty))
              AppListTile(
                leading: const Icon(Icons.info_outline),
                title: '音频规格',
                subtitle: StreamSpec.isOnline(song)
                    ? (_onlineSpec!.isEmpty ? '检测中…' : _onlineSpec)
                    : song.audioSpec,
                // 转码格式 tag + 解码器 tag 属于播放控制：仅播放器界面打开时显示，
                // 点击可切换。转码 tag 显示当前转码格式（FLAC/MP3/OPUS）或「直连」。
                trailing: widget.showPlayerControls
                    ? ValueListenableBuilder<EngineKind>(
                        valueListenable: PlayerService.instance.decoderEngine,
                        builder: (context, engine, _) => Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _TranscodeTag(
                              song: song,
                              onTap: () => _showTranscodeFormatPicker(context),
                            ),
                            const SizedBox(width: 6),
                            _DecoderTag(
                              engine: engine,
                              // 桌面端只有 media_kit（FFmpeg）引擎，
                              // 禁止手动切到 just_audio（无实现）。
                              onTap:
                                  Platform.isWindows ||
                                      Platform.isMacOS ||
                                      Platform.isLinux
                                  ? null
                                  : () => _showDecoderPicker(context, engine),
                            ),
                          ],
                        ),
                      )
                    : null,
                onTap: () {
                  final nav = Navigator.of(context);
                  nav.pop();
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

class _AppVolumeControl extends StatelessWidget {
  const _AppVolumeControl();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    // 与下方 AppListTile 的标题对齐：同用 ListTileTheme 的 contentPadding，
    // leading（图标宽 24）与标题之间留 16（ListTile 默认 horizontalTitleGap）。
    final tilePadding =
        ListTileTheme.of(
          context,
        ).contentPadding?.resolve(Directionality.of(context)) ??
        const EdgeInsets.symmetric(horizontal: 16);
    return Padding(
      padding: EdgeInsets.only(
        left: tilePadding.left,
        right: tilePadding.right,
        top: 8,
        bottom: 2,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 24,
            child: Icon(
              Icons.volume_down_rounded,
              size: 24,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: ValueListenableBuilder<double>(
              valueListenable: AppPlaybackVolumeSettings.volume,
              builder: (context, volume, _) {
                final percent = (volume * 100).round();
                return Row(
                  children: [
                    SizedBox(
                      width: 42,
                      child: Text(
                        '音量',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurface,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Slider(
                        value: volume,
                        min: 0,
                        max: 1,
                        divisions: 20,
                        label: '$percent%',
                        onChanged: AppPlaybackVolumeSettings.setVolume,
                      ),
                    ),
                    SizedBox(
                      width: 42,
                      child: Text(
                        '$percent%',
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 播放速度倍率滑条（0.1×–5.0×，0.1 步进）。与 [_AppVolumeControl] 完全同构：
/// leading 图标 + 标题「倍速」（宽 42）+ 滑条 + 右侧倍速值（宽 42 右对齐）。
/// 离散滑条，每格 0.1，松手即持久化。
class _PlaybackSpeedControl extends StatelessWidget {
  const _PlaybackSpeedControl();

  /// 显示用倍速文本：去尾零（1×、1.5×、2.5×、5×）。
  static String _formatSpeed(double speed) {
    final text = speed == speed.roundToDouble()
        ? speed.toInt().toString()
        : speed.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '');
    return '$text×';
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    // 与下方 AppListTile 的标题对齐：同用 ListTileTheme 的 contentPadding。
    final tilePadding =
        ListTileTheme.of(
          context,
        ).contentPadding?.resolve(Directionality.of(context)) ??
        const EdgeInsets.symmetric(horizontal: 16);
    return Padding(
      padding: EdgeInsets.only(
        left: tilePadding.left,
        right: tilePadding.right,
        top: 8,
        bottom: 2,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 24,
            child: Icon(
              Icons.speed_rounded,
              size: 24,
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: ValueListenableBuilder<double>(
              valueListenable: AppPlaybackSpeedSettings.speed,
              builder: (context, persisted, _) {
                final valueText = _formatSpeed(persisted);
                return Row(
                  children: [
                    SizedBox(
                      width: 42,
                      child: Text(
                        '倍速',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurface,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Slider(
                        value: persisted,
                        min: AppPlaybackSpeedSettings.minSpeed,
                        max: AppPlaybackSpeedSettings.maxSpeed,
                        divisions: 49,
                        label: valueText,
                        onChanged: (v) => PlayerService.instance.setSpeed(v),
                      ),
                    ),
                    SizedBox(
                      width: 42,
                      child: Text(
                        valueText,
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 解码引擎标签：显示当前歌曲由哪个播放器解码。可点击弹出解码器选择。
class _DecoderTag extends StatelessWidget {
  final EngineKind engine;
  final VoidCallback? onTap;
  const _DecoderTag({required this.engine, this.onTap});

  @override
  Widget build(BuildContext context) {
    final isMediaKit = engine == EngineKind.mediaKit;
    final color = isMediaKit
        ? const Color(0xFF6750A4) // 紫：FFmpeg 软解
        : const Color(0xFF00897B); // 青绿：系统解码器
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color.withValues(alpha: 0.4)),
        ),
        child: Text(
          isMediaKit ? 'FFmpeg' : '系统解码',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
      ),
    );
  }
}

/// 解码器二选一选择面板：系统解码（just_audio / ExoPlayer）或 FFmpeg（media_kit）。
class _DecoderPickerSheet extends StatelessWidget {
  final EngineKind current;

  const _DecoderPickerSheet({required this.current});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final cardColor = theme.scaffoldBackgroundColor;
    final secondaryTextColor = isDark
        ? Colors.white70
        : const Color.fromARGB(255, 100, 100, 100);

    Widget tile(EngineKind kind, String title, String subtitle, Color color) {
      final selected = kind == current;
      return AppListTile(
        leading: Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          color: selected ? color : secondaryTextColor,
        ),
        title: title,
        titleColor: selected ? color : null,
        subtitle: subtitle,
        onTap: () => Navigator.of(context).pop(kind),
      );
    }

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Center(
              child: Container(
                margin: const EdgeInsets.symmetric(vertical: 12),
                width: 32,
                height: 4,
                decoration: BoxDecoration(
                  color: isDark ? Colors.grey[800] : Colors.grey[300],
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                '选择解码器',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
            tile(
              EngineKind.justAudio,
              '系统解码',
              'ExoPlayer 硬件/系统解码，省电、支持倍速',
              const Color(0xFF00897B),
            ),
            tile(
              EngineKind.mediaKit,
              'FFmpeg 软解',
              'media_kit / libmpv，兼容性最强，支持无损与罕见格式',
              const Color(0xFF6750A4),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

/// 转码格式标签：显示当前歌曲**配置上会走**的转码格式（FLAC/MP3/OPUS）；
/// 配置为直连（未开启转码 / 源格式==转码格式 / 本曲被强制直连 / 转码已失败）
/// 时显示「直连」。可点击弹出转码格式选择。
class _TranscodeTag extends StatelessWidget {
  final SongEntity song;
  final VoidCallback? onTap;
  const _TranscodeTag({required this.song, this.onTap});

  @override
  Widget build(BuildContext context) {
    final svc = FeiNiuTranscodeService.instance;
    final player = PlayerService.instance;
    // 本曲被强制直连 / 转码已失败 → 直连
    final forcedDirect = player.isTranscodeDirect(song.id);
    final failed = player.isTranscodeFailed(song.id);
    // 按配置应转码的格式（同步，不依赖短暂的活动会话）；手动「强制转码」的
    // 歌会由 configuredTranscodeLabel 返回强制格式（不依赖全局开关）。
    final configured = forcedDirect || failed
        ? null
        : svc.configuredTranscodeLabel(song);
    final isTranscoding = configured != null;
    final label = configured ?? '直连';
    final color = isTranscoding
        ? const Color(0xFFB08000) // 琥珀：转码中
        : const Color(0xFF607D8B); // 蓝灰：直连
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color.withValues(alpha: 0.4)),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
      ),
    );
  }
}

/// 转码格式四选一选择面板：直连 / FLAC 无损 / MP3 / OPUS。选定后切换当前歌曲
/// 转码格式（直连 = 本歌强制不转码，返回 `_TranscodeChoice.direct`；格式 =
/// 本歌**强制**按该格式转码，不依赖全局「开启转码」开关）。
///
/// 高亮与转码 tag 同源（`FeiNiuTranscodeService.configuredTranscodeLabel` +
/// 强制直连/失败标记）：本歌实际直连（未开启 / 源格式==转码格式 / 超阈值判定
/// 不转 / 被强制直连 / 转码已失败）就高亮「直连」，否则高亮实际生效格式——
/// **不再高亮全局设置格式**（避免 tag 直连、选择器却选中全局 mp3 的不一致）。
/// 手动「强制转码」过的歌由 configuredTranscodeLabel 返回强制格式，高亮强制格式。
class _TranscodeFormatPickerSheet extends StatelessWidget {
  final SongEntity song;
  const _TranscodeFormatPickerSheet({required this.song});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final cardColor = theme.scaffoldBackgroundColor;
    final secondaryTextColor = isDark
        ? Colors.white70
        : const Color.fromARGB(255, 100, 100, 100);

    const labels = {
      TranscodeFormat.flac: ('FLAC', '无损转码，文件较大'),
      TranscodeFormat.mp3: ('MP3', '有损转码'),
      TranscodeFormat.opus: ('OPUS', '有损转码（体积小）'),
    };
    const color = Color(0xFFB08000);
    const directColor = Color(0xFF607D8B);

    Widget tile(
      Object? choice,
      String title,
      String subtitle, {
      required bool selected,
      required Color accent,
    }) {
      return AppListTile(
        leading: Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          color: selected ? accent : secondaryTextColor,
        ),
        title: title,
        titleColor: selected ? accent : null,
        subtitle: subtitle,
        onTap: () => Navigator.of(context).pop(choice),
      );
    }

    final player = PlayerService.instance;
    final svc = FeiNiuTranscodeService.instance;
    final forcedDirect = player.isTranscodeDirect(song.id);
    final failed = player.isTranscodeFailed(song.id);
    // 本歌实际生效的转码格式：null = 直连
    final actualFormat = forcedDirect || failed
        ? null
        : svc.configuredTranscodeLabel(song);
    final isDirect = actualFormat == null;
    TranscodeFormat? selectedFormat;
    if (!isDirect) {
      selectedFormat = TranscodeFormat.values.firstWhere(
        (f) => f.name.toUpperCase() == actualFormat,
        orElse: () => TranscodeFormat.flac,
      );
    }

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Center(
              child: Container(
                margin: const EdgeInsets.symmetric(vertical: 12),
                width: 32,
                height: 4,
                decoration: BoxDecoration(
                  color: isDark ? Colors.grey[800] : Colors.grey[300],
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                '选择转码格式',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
            tile(
              _TranscodeChoice.direct,
              '直连',
              '本曲直接播放原始文件',
              selected: isDirect,
              accent: directColor,
            ),
            for (final fmt in TranscodeFormat.values)
              tile(
                fmt,
                labels[fmt]!.$1,
                labels[fmt]!.$2,
                selected: !isDirect && fmt == selectedFormat,
                accent: color,
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

/// 转码选择面板的「直连」哨兵（与关闭面板返回 null 区分）。
enum _TranscodeChoice { direct }
