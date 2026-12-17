import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart' hide computed;

import '../../app/router/app_page_route.dart';
import '../../app/router/app_router.dart';
import '../../app/services/feiniu/api_client.dart';
import '../../app/services/feiniu/api_models.dart';
import '../../app/services/player_service.dart';
import '../../app/services/source/music_source.dart';
import '../../app/services/source/music_source_registry.dart';
import '../../app/services/source/kugou_source.dart';
import '../../app/services/source/feiniu_source.dart';
import '../../app/services/source/kuwo_source.dart';
import '../../app/services/source/migu_source.dart';
import '../../app/services/local_favorites_store.dart';
import '../../app/services/source/netease_source.dart';
import '../../app/services/source/qq_source.dart';
import '../../app/state/settings_state.dart';
import '../../app/state/song_state.dart';
import '../../app/tv/tv_layout.dart';
import '../../app/utils/api_cache_manager.dart';
import '../../app/utils/primary_tab_refresh_mixin.dart';
import '../../components/index.dart';
import '../library/library_detail_pages.dart';
import '../library/playlists_page.dart';
import '../search/unified_search_page.dart';
import '../songs/song_detail_sheet.dart';
import '../songs/songs_page.dart';
import 'home_source_switcher.dart';
import 'source_feed_page.dart';
import 'source_playlists_page.dart';
import 'widgets/home_hero_banner.dart';
import 'widgets/home_large_layout.dart';
import 'widgets/home_quick_actions.dart';
import 'widgets/home_section_header.dart';
import 'widgets/home_shortcut_menu.dart';

/// 首页缓存
class _HomeCacheData {
  final List<SongEntity>? favorites;
  final List<SongEntity>? recentSongs;
  final List<FeiNiuAlbum>? recentAlbums;
  final List<FeiNiuPlaylist>? playlists;
  final List<SongEntity>? recentTracks;

  _HomeCacheData({
    this.favorites,
    this.recentSongs,
    this.recentAlbums,
    this.playlists,
    this.recentTracks,
  });

  bool get isEmpty =>
      (favorites == null || favorites!.isEmpty) &&
      (recentSongs == null || recentSongs!.isEmpty) &&
      (recentAlbums == null || recentAlbums!.isEmpty) &&
      (playlists == null || playlists!.isEmpty) &&
      (recentTracks == null || recentTracks!.isEmpty);

  Map<String, dynamic> toJson() => {
    'favorites': favorites?.map((s) => s.toMap()).toList(),
    'recentSongs': recentSongs?.map((s) => s.toMap()).toList(),
    'recentAlbums': recentAlbums?.map((a) => a.toJson()).toList(),
    'playlists': playlists?.map((p) => p.toJson()).toList(),
    'recentTracks': recentTracks?.map((s) => s.toMap()).toList(),
  };

  static _HomeCacheData fromJson(Map<String, dynamic> json) => _HomeCacheData(
    favorites: (json['favorites'] as List?)
        ?.map((e) => SongEntity.fromMap(e as Map<String, dynamic>))
        .toList(),
    recentSongs: (json['recentSongs'] as List?)
        ?.map((e) => SongEntity.fromMap(e as Map<String, dynamic>))
        .toList(),
    recentAlbums: (json['recentAlbums'] as List?)
        ?.map((e) => FeiNiuAlbum.fromJson(e as Map<String, dynamic>))
        .toList(),
    playlists: (json['playlists'] as List?)
        ?.map((e) => FeiNiuPlaylist.fromJson(e as Map<String, dynamic>))
        .toList(),
    recentTracks: (json['recentTracks'] as List?)
        ?.map((e) => SongEntity.fromMap(e as Map<String, dynamic>))
        .toList(),
  );
}

/// 首页播放数据源：决定点播放时按队列上限请求哪个 API 填充完整队列。
enum _HomePlaySource { favorites, recentHistory, recentTracks }

/// 飞牛首页 — 云端音乐仪表板
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage>
    with SignalsMixin, PrimaryTabRefreshMixin {
  /// 后台每批为多少首歌预取地址。**只用在起播之后。**
  ///
  /// 同步那一步只解要播的那一首 —— 播放器本来就逐首按需解地址，批量那轮
  /// 只是预筛（剔掉没地址的歌免得队列卡住），不是播放的必要条件。
  /// 批次小一点下一首就更早可用；大了第一次追加来得太晚。
  static const int _backgroundBatch = 10;

  final FeiNiuApiClient _api = FeiNiuApiClient.instance;
  final PlayerService _player = PlayerService.instance;
  final GlobalKey<AppPageScaffoldState> _scaffoldKey =
      GlobalKey<AppPageScaffoldState>();

  /// 最近一次由首页卡片发起播放的来源，以及当时送进播放器的队列 id 集合。
  ///
  /// 漫游大图自动轮播的定时器。
  Timer? _roamAutoTimer;
  bool _roamAutoBusy = false;

  /// 轮播间隔。每一跳都是一次 roam-next 网络请求，太密既费流量也没意义。
  static const Duration _roamAutoInterval = Duration(minutes: 2);

  late final _loading = createSignal(true);
  late final _roamSong = createSignal<SongEntity?>(null);
  late final _roamId = createSignal<String?>(null);
  late final _roamQueue = createSignal<List<SongEntity>>([]);
  late final _favoriteSongs = createSignal<List<SongEntity>>([]);
  // 本地收藏为空时的兜底：当前源排行榜/热门歌单的歌，填进大布局「本地收藏」那
  // 一栏，别让它空着（仅桌面/平板大布局用）。收藏一旦有内容就清空、让位给收藏。
  late final _favoriteFallback = createSignal<List<SongEntity>>([]);
  late final _recentSongs = createSignal<List<SongEntity>>([]);
  late final _recentAlbums = createSignal<List<FeiNiuAlbum>>([]);
  late final _playlists = createSignal<List<FeiNiuPlaylist>>([]);
  late final _recentTracks = createSignal<List<SongEntity>>([]);

  /// 「最新歌曲」的候选池：接口拉一大把，首页只露 [_latestVisible] 首，
  /// 每 [_latestShuffleInterval] 从池子里重新抽一批 —— 只拉 4 首的话
  /// 首页永远是同样那几首。换得太勤反而晃眼，两分钟一次。
  List<SongEntity> _latestPool = const [];
  // 露 8 首：原来 5 首在侧边栏（抽屉）模式下方留白明显，多铺几首占满。
  static const int _latestVisible = 8;
  static const int _latestPoolSize = 40;
  static const Duration _latestShuffleInterval = Duration(minutes: 2);
  Timer? _latestShuffleTimer;
  final Random _random = Random();
  late final _isRefreshing = createSignal(false);

  /// 首页顶部大图的标签：飞牛是「漫游 · 随心听」，网易云是「私人 FM」等。
  late final _heroLabel = createSignal<String>('漫游 · 随心听');

  /// 当前音乐源。首页所有数据都从它取，不再直接调飞牛接口。
  MusicSource get _source => MusicSourceRegistry.instance.current.value;

  @override
  void initState() {
    super.initState();
    debugPrint('[HomePage#$_instanceId] initState');
    _loadAll();
    _maybeShowTvEdgeHint();
    _roamAutoTimer = Timer.periodic(_roamAutoInterval, (_) => _autoRoamTick());
    _latestShuffleTimer = Timer.periodic(
      _latestShuffleInterval,
      (_) => _shuffleLatestTick(),
    );
    _player.isPlaying.addListener(_onPlayingChanged);
    MusicSourceRegistry.instance.current.addListener(_onSourceChanged);
    // 登录 / 登出后源没换但内容变了，也要重拉。
    MusicSourceRegistry.instance.revision.addListener(_onSourceChanged);
    // 本地收藏变了（点了心形），收藏卡预览跟着刷新。
    LocalFavoritesStore.instance.revision.addListener(_loadFavorites);
  }

  /// 换源后整页重新拉取。清掉播放来源标记，否则卡片按钮会残留上一个源的状态。
  void _onSourceChanged() {
    if (!mounted) return;
    _latestPool = const [];
    // 漫游状态要立刻清掉。留着的话大图上还是上一个源的那首，用户这时候
    // 点播放，放出来的就是上一个源的歌 —— 切到网易云却放了飞牛的曲子。
    _roamSong.value = null;
    _roamQueue.value = const [];
    _roamId.value = null;
    _loading.value = true;
    unawaited(_loadAll(forceRefresh: true));
  }

  @override
  void dispose() {
    debugPrint('[HomePage#$_instanceId] dispose');
    // 漫游扩展器挂在全局播放器上，不摘掉的话这个已经死了的首页还会继续被
    // 回调，往正在播的队列里追加它那条漫游链的歌。
    if (_player.queueExtender == _roamQueueExtender) {
      _player.queueExtender = null;
    }
    _roamAutoTimer?.cancel();
    _latestShuffleTimer?.cancel();
    _heroLingerTimer?.cancel();
    _player.isPlaying.removeListener(_onPlayingChanged);
    MusicSourceRegistry.instance.current.removeListener(_onSourceChanged);
    MusicSourceRegistry.instance.revision.removeListener(_onSourceChanged);
    LocalFavoritesStore.instance.revision.removeListener(_loadFavorites);
    super.dispose();
  }

  /// 漫游大图自动换一首。
  ///
  /// 几种情况要跳过，否则纯属白跑网络请求、甚至干扰用户：
  /// - 首页不在前台（切到别的 tab、或播放页盖在上面）；
  /// - 正在播这首漫游歌 —— 换掉的话大图按钮会从「暂停」跳回「播放」，
  ///   等于在用户眼皮底下把他正在听的那首换走了；
  /// - 上一跳还没回来。
  void _autoRoamTick() {
    if (!mounted || _roamAutoBusy) return;
    if (primaryNavigationShellActive && primaryNavigationIndex.value != 0) {
      return;
    }
    if (AppLayoutSettings.playerRouteActive.value) return;
    // 在播**或暂停**都不换 —— 原来只判 _heroIsPlaying，于是暂停期间那个
    // 两分钟的定时器照样把卡片上的歌换掉了。用户明确要求：当前这首还在
    // 播放器里（不管在播还是停着），就别刷成别的歌。
    if (_heroIsCurrentTrack) return;
    _roamAutoBusy = true;
    unawaited(
      _refreshRoam(silent: true).whenComplete(() => _roamAutoBusy = false),
    );
  }

  /// TV 首次启动：展示「按右键打开播放页」提示（只一次，会话级别持久化）。
  void _maybeShowTvEdgeHint() {
    if (!AppLayoutSettings.tvMode.value) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (!await AppLayoutSettings.consumeTvEdgeHint()) return;
      if (!mounted) return;
      AppToast.show(context, '遥控器：按 ← 打开侧栏，按 → 打开播放页');
    });
  }

  @override
  int get primaryTabIndex => 0;

  @override
  Future<void> onPrimaryTabActivated() async {
    if (mounted) await _loadAll();
  }

  /// 活着的 HomePage 实例序号。
  ///
  /// 日志里每一行都成对出现，重入闸和 tab 激活那两处都排除掉之后，剩下的
  /// 解释只有「同时存在两个 State」。把序号打进日志，一眼就能看出是同一个
  /// 实例跑了两遍，还是两个实例各跑一遍。
  static int _instanceSeq = 0;
  late final int _instanceId = ++_instanceSeq;

  /// 整页刷新的重入闸。
  ///
  /// 触发口有四个：initState、tab 激活、下拉刷新、换源。换源那条尤其容易
  /// 连响两次（`setCurrent` 动 current，登录回调又动 revision），两趟完整
  /// 刷新并发跑，日志里所有行成对出现、请求量翻倍，界面还被连着覆盖两次。
  bool _loadInFlight = false;

  Future<void> _loadAll({bool forceRefresh = false}) async {
    if (_loadInFlight) return;
    _loadInFlight = true;
    try {
      var force = forceRefresh;
      // 换源正好撞上另一趟刷新时，光靠上面的闸会把新源那次请求丢掉，首页
      // 就停在旧源的内容上。所以刷完再对一次源：变了就补一趟。
      for (var round = 0; round < 3; round++) {
        final loadedSource = _source.id;
        await _runLoadAll(forceRefresh: force);
        if (!mounted || _source.id == loadedSource) break;
        force = true;
      }
    } finally {
      _loadInFlight = false;
    }
  }

  Future<void> _runLoadAll({bool forceRefresh = false}) async {
    const homeCacheScope = 'home';
    final homeCacheKey = 'dashboard_${_source.id}';

    // 缓存永久保留（读取 ignoreTtl，TTL 不淘汰），但只用于快速渲染：
    // 命中后立即展示，同时继续在后台异步刷新数据，完成后覆盖缓存。
    //
    // 只在**首次加载**（_loading 还是 true）读它。从别的页面回到首页时内存
    // 里已经是同一批数据，再套一遍缓存等于把每个列表换成一份反序列化出来的
    // 新对象，列表整体重建、封面控件跟着重新挂载 —— 就是「回首页后最新歌曲
    // 的封面闪一下重刷」。
    if (!forceRefresh && _loading.value) {
      final cachedJson = await ApiCacheManager.instance.getPersisted(
        homeCacheScope,
        homeCacheKey,
      );
      if (cachedJson != null && mounted) {
        try {
          final cached = _HomeCacheData.fromJson(
            jsonDecode(cachedJson) as Map<String, dynamic>,
          );
          if (!mounted) return;
          if (cached.favorites != null) {
            _favoriteSongs.value = cached.favorites!;
          }
          if (cached.recentSongs != null) {
            _recentSongs.value = cached.recentSongs!;
          }
          if (cached.recentAlbums != null) {
            _recentAlbums.value = cached.recentAlbums!;
          }
          if (cached.playlists != null) {
            _playlists.value = cached.playlists!;
          }
          if (cached.recentTracks != null) {
            _recentTracks.value = cached.recentTracks!;
          }
          _loading.value = false;
          _preloadHomeCovers();
        } catch (e, stack) {
          // 缓存解析失败则忽略，但记录到调试日志便于排查
          debugPrint('[HomePage] cache parse error: $e\n$stack');
        }
      }
    }

    // 后台异步刷新最新数据（缓存渲染后继续执行），完成后写回缓存
    _isRefreshing.value = !_loading.value; // 非首次加载才显示右上角转圈
    await Future.wait([
      _loadRoam(force: forceRefresh),
      _loadFavorites(),
      _loadRecentHistory(),
      _loadRecentAlbums(),
      _loadPlaylists(),
      _loadRecentTracks(),
    ]);
    if (mounted) {
      _loading.value = false;
      _isRefreshing.value = false;
      _preloadHomeCovers();
      debugPrint(
        '[HomePage#$_instanceId] loadAll done: '
        'favorites=${_favoriteSongs.value.length} '
        'history=${_recentSongs.value.length} '
        'albums=${_recentAlbums.value.length} '
        'playlists=${_playlists.value.length} '
        'tracks=${_recentTracks.value.length}',
      );
      // 写回缓存（永久保留，下次启动仍用于渲染）
      try {
        final data = _HomeCacheData(
          favorites: _favoriteSongs.value,
          recentSongs: _recentSongs.value,
          recentAlbums: _recentAlbums.value,
          playlists: _playlists.value,
          recentTracks: _recentTracks.value,
        );
        await ApiCacheManager.instance.set(
          scope: homeCacheScope,
          key: homeCacheKey,
          jsonData: jsonEncode(data.toJson()),
        );
      } catch (e, stack) {
        debugPrint('[HomePage] cache write error: $e\n$stack');
      }
    }
  }

  void _preloadHomeCovers() {
    if (!mounted) return;
    final api = FeiNiuApiClient.instance;
    final headers = FeiNiuApiClient.imageAuthHeaders();

    // 把 coverId 变成真正会被请求的地址，规则必须和 ArtworkWidget 一致。
    //
    // 非飞牛的源（网易云）在 coverId 里存的就是公网直链。之前这里一律套
    // api.coverUrl()，拼出 `…/static/cover?coverId=http%3A//p4.music…`
    // 这种 NAS 一律 400 的地址：预热的是错地址，真正要显示的那批一张都没
    // 预热到 —— 换网易云后首页封面每次都得现下。返回值第二项表示是不是
    // 公网直链，直链不能带飞牛的鉴权头。
    (String, bool) coverOf(String coverId, {int? updatedAt}) {
      if (coverId.startsWith('http')) return (coverId, true);
      return (
        api.coverUrl(
          coverId,
          size: FeiNiuApiClient.coverRequestSize,
          updatedAt: updatedAt,
        ),
        false,
      );
    }

    // 预加载首页所有可见封面（最多 40 张）
    final covers = <(String, bool)>[
      // Hero Banner 主视觉 — 大尺寸首帧
      if (_heroSong != null &&
          _heroSong!.coverId != null &&
          _heroSong!.coverId!.isNotEmpty)
        coverOf(_heroSong!.coverId!, updatedAt: _heroSong!.updatedAt),
      // 收藏歌曲封面
      for (final s in _favoriteSongs.value.take(9))
        if (s.coverId != null && s.coverId!.isNotEmpty)
          coverOf(s.coverId!, updatedAt: s.updatedAt),
      // 最近播放封面
      for (final s in _recentSongs.value.take(9))
        if (s.coverId != null && s.coverId!.isNotEmpty)
          coverOf(s.coverId!, updatedAt: s.updatedAt),
      // 最近添加歌曲封面
      for (final s in _recentTracks.value.take(9))
        if (s.coverId != null && s.coverId!.isNotEmpty)
          coverOf(s.coverId!, updatedAt: s.updatedAt),
      // 专辑封面 — FeiNiuAlbum 无 updatedAt
      for (final a in _recentAlbums.value.take(10))
        if (a.coverId != null && a.coverId!.isNotEmpty) coverOf(a.coverId!),
      // 歌单封面
      for (final p in _playlists.value.take(10))
        if (p.coverId != null && p.coverId!.isNotEmpty)
          coverOf(p.coverId!, updatedAt: p.updatedAt),
    ];
    for (final (url, isRemote) in covers) {
      if (!mounted) break;
      try {
        unawaited(
          precacheImage(
            CachedNetworkImageProvider(url, headers: isRemote ? null : headers),
            context,
          ),
        );
      } catch (_) {
        // 外壳可能正在卸载：deactivate 到 unmount 之间的窗口内 State.mounted
        // 仍为 true（_element 尚未置空），但元素已失活，precacheImage 内部的
        // DefaultAssetBundle.of(context) 会抛 "Looking up a deactivated
        // widget's ancestor"。封面预加载是尽力而为的缓存预热，跳过即可。
      }
    }
  }

  Future<void> _loadRoam({bool force = false}) async {
    // 大图已经有内容就不重取。从别的页面回首页会走一次整页刷新，那时候把
    // 大图换掉等于「一切页面回来歌就变了」。换源和下拉刷新才强制重取，
    // 常规的自动换一首交给 _autoRoamTick。
    if (!force && _roamSong.value != null) return;
    final hero = await _source.hero();
    if (!mounted) return;
    if (hero == null) {
      _roamSong.value = null;
      _roamQueue.value = const [];
      _roamId.value = null;
      return;
    }
    _roamId.value = hero.chainId;
    _roamSong.value = hero.song;
    _roamQueue.value = hero.queue;
    _heroLabel.value = hero.label;
  }

  /// 漫游刷新：换一首漫游歌曲（不打断播放）。
  ///
  /// 用 roam-next 拉取下一首，更新 Banner 显示、_roamId 与 _roamQueue。
  /// 不触碰正在播放的队列——历史问题：播放中刷新把新歌 insertNext 进播放
  /// 队列会重建当前 run，打断正在播放的音乐。需要播放新歌时由用户点 Banner
  /// 触发 [_extendAndPlay]（以当前显示歌为队首重开队列）。
  Future<void> _refreshRoam({bool silent = false}) async {
    final hero = await _source.refreshHero();
    if (hero == null || !mounted) {
      if (!silent && mounted) {
        AppToast.showGlobal('获取推荐歌曲失败', type: ToastType.error);
      }
      return;
    }
    _roamId.value = hero.chainId;
    _roamSong.value = hero.song;
    _heroLabel.value = hero.label;
    // 队列以「当前显示的这首」为队首：点播放时播的就是大图上这首。
    _roamQueue.value = hero.queue;
  }

  /// 两批歌是不是同一批（按 id 逐个比）。
  ///
  /// 每次刷新拿到的都是**新构造**的 SongEntity 列表，直接赋值必定触发重建，
  /// 列表行连带封面控件一起重新挂载，已经缓存好的图也会先闪一下占位图 ——
  /// 「从别的页面回首页，最新歌曲的封面重刷一遍」就是这么来的。后台刷新
  /// 绝大多数时候结果和屏幕上的一模一样，这时候什么都不做才对。
  static bool _sameSongs(List<SongEntity> a, List<SongEntity> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id) return false;
    }
    return true;
  }

  Future<void> _loadFavorites() async {
    // 首页只展示前几首；点播放时再按队列上限拉完整列表。
    // 收藏改本地为主：本地收藏（全部源）+ 当前源云端，去重后取前几首预览。
    await LocalFavoritesStore.instance.ensureLoaded();
    final local = LocalFavoritesStore.instance.list();
    final seen = {for (final s in local) s.id};
    final merged = <SongEntity>[...local];
    try {
      for (final s in await _source.feed(HomeFeed.favorites)) {
        if (seen.add(s.id)) merged.add(s);
      }
    } catch (_) {}
    final songs = merged.length > 10 ? merged.sublist(0, 10) : merged;
    if (mounted && !_sameSongs(_favoriteSongs.value, songs)) {
      _favoriteSongs.value = songs;
    }
    // 收藏空了就去拉当前源排行榜填空位；有收藏就把兜底清掉（仅大布局会用到）。
    if (songs.isEmpty) {
      if (AppLayoutSettings.effectiveTabletMode) {
        unawaited(_loadFavoriteFallback());
      }
    } else if (_favoriteFallback.value.isNotEmpty) {
      _favoriteFallback.value = const [];
    }
  }

  /// 当前源「排行榜/热门歌单」第一个的歌，给空收藏栏兜底。
  ///
  /// 走各源已有的排行榜（QQ/网易云/咪咕有 toplists），其余源退回第一个歌单；
  /// 失败就留空（和原来一样显示空状态）。只在大布局（桌面/平板）触发。
  Future<void> _loadFavoriteFallback() async {
    try {
      final src = _source;
      List<SourcePlaylist> charts;
      if (src is QQSource) {
        charts = await src.toplists();
      } else if (src is NetEaseSource) {
        charts = await src.toplists();
      } else if (src is MiguSource) {
        charts = await src.toplists();
      } else if (src is KuwoSource) {
        charts = await src.toplists();
      } else {
        charts = await src.playlists(limit: 1);
      }
      if (charts.isEmpty) {
        if (mounted) _favoriteFallback.value = const [];
        return;
      }
      final loadedSource = src.id;
      final songs = await src.playlistSongs(charts.first.id);
      // 拉的过程中换了源就丢弃，别把上一个源的榜单塞进来。
      if (!mounted || _source.id != loadedSource) return;
      _favoriteFallback.value = songs.length > 10
          ? songs.sublist(0, 10)
          : songs;
    } catch (_) {
      if (mounted) _favoriteFallback.value = const [];
    }
  }

  Future<void> _loadRecentHistory() async {
    final songs = await _source.feed(HomeFeed.recentPlayed);
    if (mounted && !_sameSongs(_recentSongs.value, songs)) {
      _recentSongs.value = songs;
    }
  }

  Future<void> _loadRecentAlbums() async {
    // 专辑目前只有飞牛实现（大屏布局在用），其它源直接跳过。
    if (_source.id != 'feiniu') {
      if (mounted) _recentAlbums.value = const [];
      return;
    }
    try {
      final pageData = await _api.getAlbumList(
        page: 1,
        size: 10,
        sort: 'newTrackAddedAt,desc',
      );
      if (mounted) _recentAlbums.value = pageData.list;
    } catch (e, stack) {
      debugPrint('[HomePage] albums error: $e\n$stack');
    }
  }

  Future<void> _loadPlaylists() async {
    if (_source.id != 'feiniu') {
      // 歌单区块只做飞牛。用同一套封面轮播渲染网易云歌单试过了，混在
      // 首页里不好看，去掉；真要做得单开一页而不是塞成一排。
      if (mounted) _playlists.value = const [];
      return;
    }
    try {
      final pageData = await _api.getPlaylistList(page: 1, size: 10);
      if (mounted) _playlists.value = pageData.list;
    } catch (e, stack) {
      debugPrint('[HomePage] playlists error: $e\n$stack');
    }
  }

  Future<void> _loadRecentTracks() async {
    final songs = await _source.feed(
      HomeFeed.latestSongs,
      limit: _latestPoolSize,
    );
    if (!mounted) return;
    _latestPool = songs;
    // 正在展示的那批还在池子里就别动 —— 每次回首页都换一批同样是闪。
    // 换歌交给 30 秒的定时器。
    final poolIds = {for (final s in songs) s.id};
    final current = _recentTracks.value;
    final stillValid =
        current.isNotEmpty && current.every((s) => poolIds.contains(s.id));
    if (!stillValid) _pickLatestSample();
  }

  /// 从候选池里随机抽 [_latestVisible] 首铺到首页。
  void _pickLatestSample() {
    if (!mounted) return;
    final pool = _latestPool;
    if (pool.length <= _latestVisible) {
      if (!_sameSongs(_recentTracks.value, pool)) _recentTracks.value = pool;
      return;
    }
    // 抽到和当前一模一样时再试两次，免得「换一批」看着像没动。
    var sample = const <SongEntity>[];
    for (var attempt = 0; attempt < 3; attempt++) {
      sample = (List<SongEntity>.of(
        pool,
      )..shuffle(_random)).take(_latestVisible).toList();
      if (!_sameSongs(_recentTracks.value, sample)) break;
    }
    if (!_sameSongs(_recentTracks.value, sample)) _recentTracks.value = sample;
  }

  /// 定时换一批。首页不在前台时不动，免得用户回来时内容已经变了。
  void _shuffleLatestTick() {
    if (!mounted || _latestPool.length <= _latestVisible) return;
    if (primaryNavigationShellActive && primaryNavigationIndex.value != 0) {
      return;
    }
    if (AppLayoutSettings.playerRouteActive.value) return;
    _pickLatestSample();
  }

  /// 长按歌曲 → 弹出与歌曲页同款的长按面板
  void _showSongDetail(SongEntity song) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => SongDetailSheet(
        song: song,
        onUpdated: (_) => _loadAll(forceRefresh: true),
      ),
    );
  }

  /// 漫游播放 — 播放首页当前显示的漫游歌曲，播完后自动下一首随机。
  ///
  /// 用 [_heroSong] 兜底：漫游歌未加载时（接口失败/卡住），Banner 显示的是
  /// 收藏/最近兜底歌，点击播放必须与其一致，否则「显示歌 ≠ 实际播放」。
  void _playRoam() {
    final song = _heroSong;
    if (song == null) {
      debugPrint('[HomePage] playRoam: no song available');
      return;
    }
    unawaited(_extendAndPlay(song));
  }

  /// 漫游队列扩展器 — 每次队列快播完时调用 roam-next 获取新歌曲追加
  /// 队列快播完时追加：飞牛走 roam-next，其它源取下一批推荐。
  Future<List<SongEntity>> _roamQueueExtender() async {
    final hero = await _source.refreshHero();
    if (hero == null) return const [];
    if (mounted) _roamId.value = hero.chainId;
    return hero.queue;
  }

  Future<void> _extendAndPlay(SongEntity first) async {
    try {
      // 直接用 banner 当前漫游链：_loadRoam 已用 getRoamStart 拿到
      // current（显示歌）+ next，并存于 _roamQueue / _roamId。用这套队列
      // 播放既保证播的是 banner 显示的歌，又保证队列、roamId 同一条链，
      // 点下一曲不会新开队列。
      var songs = _roamQueue.value;
      if (songs.isEmpty) {
        songs = [first];
      }
      // 公网源要先筛掉拿不到地址的。不筛的话，队列里夹着的会员曲会在
      // playQueue 内部构建播放源时抛异常，直接掉进下面的 catch，退化成
      // 「只播大图这一首」——会员曲占比高的源几乎必踩。
      //
      // 队列只给前一段。
      //
      // 上一版只收窄了「预取」的范围，队列照样是整整 60 首 —— 没用：
      // playQueue 之后播放器要为**整个队列**构建播放源，剩下那 35 首照样被
      // 逐个解析，总请求数一点没少（日志里表现为「队列 25 首」之后又冒出
      // 一批 status=2）。真正的杠杆是队列本身要短。
      //
      // 队尾由播放器的漫游续接负责（_roamQueueExtender），听得到底自然会续。
      // 只同步解大图那一首。剩下的交给漫游续接器（_roamQueueExtender）——
      // 这条路本来就有续接机制，不需要再叠一个后台填充。
      final prepared = await _source.prepareQueue([first]);
      if (!mounted) return;
      if (prepared.isEmpty) {
        AppToast.showGlobal('这首取不到播放地址', type: ToastType.error);
        return;
      }
      // 大图那首若被筛掉了就从头播，别把索引落在别人身上。
      final startAt = prepared.indexWhere((s) => s.id == first.id);
      songs = prepared;
      final roamId = _roamId.value;
      if (mounted) {
        // mode: shuffle + roamId 直接传入 playQueue：playQueue 内部会清空
        // 再恢复 roamId，消除「返回后手动恢复」的时序窗口，确保点下一曲时
        // 走 roam-next 追加分支而非 getRoamStart 新开队列。
        debugPrint(
          '[HomePage] extendAndPlay queue=${songs.map((s) => s.title).join(',')} '
          'roamId=$roamId',
        );
        await _player.playQueue(
          songs,
          startAt >= 0 ? startAt : 0,
          mode: PlaybackMode.shuffle,
          roamChainId: roamId,
        );
        debugPrint('[HomePage] extendAndPlay done, roamId=$roamId');
        // 后续走 PlayerService 内部漫游扩展逻辑（随机模式下播完/切歌追加下一首）
        _player.queueExtender = _roamQueueExtender;
      }
    } catch (e) {
      debugPrint('[HomePage] roam play error: $e');
      await _player.playQueue(
        [first],
        0,
        mode: PlaybackMode.shuffle,
        roamChainId: _roamId.value,
      );
      _player.queueExtender = _roamQueueExtender;
    }
  }

  void _openAlbumDetail(FeiNiuAlbum album) {
    Navigator.of(context).push(
      buildAppPageRoute<void>(
        (_) => AlbumDetailPage(albumName: album.name, albumGuid: album.guid),
      ),
    );
  }

  void _openPlaylistDetail(FeiNiuPlaylist playlist) {
    Navigator.of(context).push(
      buildAppPageRoute<void>(
        (_) => PlaylistDetailPage(playlistId: playlist.guid),
      ),
    );
  }

  /// 首页大图当前展示的是「正在播放」而不是漫游推荐。
  ///
  /// 首页关掉了迷你播放条（见 AppPageScaffold.showMiniPlayer），不借这张图的话
  /// 整个首页看不到当前在放什么。
  /// 暂停后大图还停留在「正在播放」上的时长。
  ///
  /// 没有这个窗口的话，一按暂停 isPlaying 立刻变 false，大图当帧就切回漫游
  /// 那首，而按钮回调 [_togglePlayRoam] 拿到的 hero 已经是漫游歌、playingThis
  /// 为 false，于是直接开始播漫游 —— 表现就是「暂停按不动，一按反而换歌」。
  static const Duration _heroLingerAfterPause = Duration(seconds: 3);

  /// 暂停后大图停留到这个时刻；null = 没在挽留。
  DateTime? _heroLingerUntil;
  Timer? _heroLingerTimer;

  bool get _heroShowsNowPlaying {
    if (_player.currentSongSignal.value == null) return false;
    if (_player.isPlayingSignal.value) return true;
    // **暂停不再只挽留 3 秒。**
    //
    // 原来 3 秒一过卡片就翻回漫游推荐那首，连带两个现象：卡片「自己刷走了」，
    // 以及再点播放时 _togglePlayRoam 里的 playingThis 已经为 false，掉进
    // _playRoam() 从头播漫游那首 —— 看着就是「暂停久了变成从头播」。
    // 注释里记着上一次为同类问题把窗口从 0 延到 3 秒，显然还是不够；
    // 正确的条件不是「刚暂停多久」而是「播放器还停在这首上没有」。
    //
    // 用 position > 0 而不是仅 currentSong != null：区分「暂停在半首歌上」
    // 和「刚启动恢复了队列但一秒没播过」，后者该让漫游推荐正常出场。
    if (_player.snapshot.value.position > Duration.zero) return true;
    final until = _heroLingerUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// 播放状态一变就更新挽留窗口。放监听里而不是 build 里算，避免在构建
  /// 过程中改状态。
  /// 开一个挽留窗口，让大图暂停后先停在当前这首上。
  ///
  /// **必须 setState**：上一版只改了字段就返回，而大图那棵树是 Watch.builder
  /// 由信号驱动重建的 —— 暂停时 isPlayingSignal 先变、重建先跑，那一帧
  /// _heroLingerUntil 还是 null，hero 已经切回漫游；等这个监听回调再改字段时
  /// 已经没人重建了。表现就是「暂停按不动」。
  /// 点大图封面。
  ///
  /// 大图展示的是「当前播放」时切下一曲；展示漫游推荐时（没在播）换一首 ——
  /// 那种状态下队列可能是空的，next() 点了没反应，等于一个死区。
  /// 两种状态下语义一致：都是「换一个」。
  void _heroArtworkTapped() {
    if (_heroShowsNowPlaying) {
      unawaited(_player.next());
    } else {
      _refreshRoam();
    }
  }

  /// 大播放条雷达按钮长按：上一曲（换一首在封面点按 / 右上角刷新）。
  void _heroPlayLongPressed() {
    if (!_heroShowsNowPlaying) return;
    unawaited(_player.previous());
  }

  void _startHeroLinger() {
    _heroLingerTimer?.cancel();
    _heroLingerUntil = DateTime.now().add(_heroLingerAfterPause);
    _heroLingerTimer = Timer(_heroLingerAfterPause, () {
      _heroLingerTimer = null;
      _heroLingerUntil = null;
      if (mounted) setState(() {});
    });
    if (mounted) setState(() {});
  }

  void _onPlayingChanged() {
    if (_player.isPlaying.value) {
      _heroLingerTimer?.cancel();
      _heroLingerTimer = null;
      _heroLingerUntil = null;
      return;
    }
    if (_player.currentSongSignal.value == null) return;
    _startHeroLinger();
  }

  /// 大图借去显示「正在播放」时整卡可点，进播放/歌词页。
  ///
  /// 展示漫游推荐时不挂这个：那首歌还没开始放，点整卡没有合理去处，
  /// 让用户只能点按钮反而更清楚。卡片内的播放/换一首按钮在上层，会先
  /// 吃掉点击，不会误触发。
  /// 大卡片空白处的点击。
  ///
  /// 分两种语义：
  /// - 正在播（或暂停在这首上）→ 进播放/歌词页，看当前这首；
  /// - 没在播 → 把这张卡背后的**那一整条队列**摊开成列表。卡片上只露一首，
  ///   但它本来就是从一个队列里挑出来的，看不到其余几十首挺可惜。
  ///
  /// 队列是空的时候不挂手势 —— 点开一个空列表比点不动更糟。
  Widget _wrapHeroTap(Widget banner) {
    if (_heroShowsNowPlaying) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.of(context).pushNamed(AppRoutes.player),
        child: banner,
      );
    }
    final queue = _roamQueue.value;
    if (queue.isEmpty) return banner;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () =>
          _openSourceSongList(_heroDisplayLabel, () async => _roamQueue.value),
      child: banner,
    );
  }

  /// 大图上的小标签：借去显示当前播放时改成「正在播放」，否则还是漫游的标签。
  String get _heroDisplayLabel =>
      _heroShowsNowPlaying ? '正在播放' : _heroLabel.value;

  /// 漫游歌曲为空时，用第一首收藏/最近歌曲兜底，保证 Hero 始终有内容
  SongEntity? get _heroSong {
    // 播放中就把这张大图借给「正在播放」；停下来它自己变回漫游。
    // _togglePlayRoam 里本来就有「点的是当前播放那首就 togglePlayPause」的
    // 分支，所以按钮语义不用另外改。
    if (_heroShowsNowPlaying) return _player.currentSongSignal.value;
    final roam = _roamSong.value;
    if (roam != null) return roam;
    if (_favoriteSongs.value.isNotEmpty) return _favoriteSongs.value.first;
    if (_recentSongs.value.isNotEmpty) return _recentSongs.value.first;
    if (_recentTracks.value.isNotEmpty) return _recentTracks.value.first;
    return null;
  }

  void _openPlaylistsPage() {
    Navigator.of(context).pushNamed(AppRoutes.playlists);
  }

  void _openDownloads() {
    Navigator.of(context).pushNamed(AppRoutes.downloads);
  }

  /// 「本地」快捷入口：跨源汇总已下载歌曲，各源统一放在快捷区最右。
  HomeShortcutItem _localShortcut() => HomeShortcutItem(
    icon: Icons.download_done_rounded,
    label: '本地',
    accent: const Color(0xFF22C55E),
    onTap: _openDownloads,
  );

  /// 首页快捷入口，按源给不同的一组。飞牛是曲库维度（歌单/歌手/专辑/风格），
  /// 网易云和酷狗各换成它自己有的那几样，**没有的能力一律不放** ——
  /// 摆个点进去是空的入口更糟。
  List<HomeShortcutItem> _shortcutItems() {
    // 飞牛之外的源没有歌手 / 专辑 / 风格那套曲库概念，摆着点进去是空的 ——
    // 网易云那次已经这么改过，QQ 这次漏了，还落到飞牛那一套上，点「歌单」
    // 直接报 "No host specified in URI"（访客模式压根没连 NAS）。
    // 酷狗比扣扣音乐多两样：每日推荐（免登录）和私人漫游（要登录，
    // 拿不到会退每日推荐）。同样遵循「没有的能力不摆出来」。
    if (_source.id == 'kugou') {
      final source = KugouSource.instance;
      return [
        HomeShortcutItem(
          icon: Icons.leaderboard_rounded,
          label: '排行榜',
          accent: const Color(0xFFEC4899),
          onTap: () => _openSourcePlaylists(
            '排行榜',
            source.toplists,
            onRefresh: () async => source.reset(),
          ),
        ),
        HomeShortcutItem(
          icon: Icons.queue_music_rounded,
          label: '歌单',
          accent: const Color(0xFF3B82F6),
          onTap: () => _openSourcePlaylists(
            '${source.label}歌单',
            () => source.playlists(limit: 600),
            categoriesLoader: source.playlistCategoryGroups,
            categoryLoader: source.playlistsByCategory,
            onRefresh: () => _resetAndReload(source),
            // 广场一页就一百多 KB，600 个要翻 20 页。等齐了再画会一直转圈，
            // 退出再进又重头打。第一页到了就先显示。
            progressiveLoader: (onPartial) =>
                source.loadPlaylists(onPartial, limit: 600),
          ),
        ),
        HomeShortcutItem(
          icon: Icons.people_rounded,
          label: '歌手',
          accent: const Color(0xFF14B8A6),
          onTap: () => _openSourcePlaylists(
            '歌手',
            source.artists,
            categoriesLoader: source.artistCategoryGroups,
            categoryLoader: source.artistsByCategory,
            onRefresh: () async => source.reset(),
          ),
        ),
        _localShortcut(),
      ];
    }
    if (_source.id == 'qq') {
      final source = QQSource.instance;
      return [
        HomeShortcutItem(
          icon: Icons.leaderboard_rounded,
          label: '排行榜',
          accent: const Color(0xFFEC4899),
          onTap: () => _openSourcePlaylists(
            '排行榜',
            source.toplists,
            onRefresh: () async => source.reset(),
          ),
        ),
        HomeShortcutItem(
          icon: Icons.queue_music_rounded,
          label: '歌单',
          accent: const Color(0xFF3B82F6),
          onTap: () => _openSourcePlaylists(
            '${source.label}歌单',
            () => source.playlists(limit: 30),
            categoriesLoader: source.playlistCategoryGroups,
            categoryLoader: source.playlistsByCategory,
            onRefresh: () async => source.reset(),
          ),
        ),
        HomeShortcutItem(
          icon: Icons.people_rounded,
          label: '歌手',
          accent: const Color(0xFF14B8A6),
          onTap: () => _openSourcePlaylists(
            '歌手',
            source.artists,
            categoriesLoader: source.artistCategoryGroups,
            categoryLoader: source.artistsByCategory,
            onRefresh: () async => source.reset(),
          ),
        ),
        _localShortcut(),
      ];
    }
    if (_source.id == 'kuwo') {
      final source = KuwoSource.instance;
      return [
        // 2026-11-05 补上排行榜（32 个榜）和推荐歌单：酷我 www 接口被挡后改走
        // qukudata / kbangserver / wapi classify / nplserver，都不用登录。
        HomeShortcutItem(
          icon: Icons.leaderboard_rounded,
          label: '排行榜',
          accent: const Color(0xFFEC4899),
          onTap: () => _openSourcePlaylists('排行榜', source.toplists),
        ),
        HomeShortcutItem(
          icon: Icons.queue_music_rounded,
          label: '歌单',
          accent: const Color(0xFF3B82F6),
          onTap: () => _openSourcePlaylists(
            '${source.label}歌单',
            () => source.playlists(limit: 30),
            categoriesLoader: source.playlistCategoryGroups,
            categoryLoader: source.playlistsByCategory,
          ),
        ),
        HomeShortcutItem(
          icon: Icons.people_rounded,
          label: '歌手',
          accent: const Color(0xFF14B8A6),
          onTap: () => _openSourcePlaylists(
            '歌手',
            source.artists,
            categoriesLoader: source.artistCategoryGroups,
            categoryLoader: source.artistsByCategory,
          ),
        ),
        _localShortcut(),
      ];
    }
    if (_source.id == 'migu') {
      final source = MiguSource.instance;
      return [
        HomeShortcutItem(
          icon: Icons.leaderboard_rounded,
          label: '排行榜',
          accent: const Color(0xFFEC4899),
          onTap: () => _openSourcePlaylists('排行榜', source.toplists),
        ),
        HomeShortcutItem(
          icon: Icons.queue_music_rounded,
          label: '歌单',
          accent: const Color(0xFF3B82F6),
          onTap: () => _openSourcePlaylists(
            '${source.label}歌单',
            () => source.playlists(limit: 30),
            categoriesLoader: source.playlistCategoryGroups,
            categoryLoader: source.playlistsByCategory,
          ),
        ),
        HomeShortcutItem(
          icon: Icons.people_rounded,
          label: '歌手',
          accent: const Color(0xFF14B8A6),
          onTap: () => _openSourcePlaylists(
            '歌手',
            source.artists,
            categoriesLoader: source.artistCategoryGroups,
            categoryLoader: source.artistsByCategory,
          ),
        ),
        _localShortcut(),
      ];
    }
    if (_source.id != 'feiniu' && _source.id != 'netease') {
      final source = _source;
      return [
        HomeShortcutItem(
          icon: Icons.queue_music_rounded,
          label: '歌单',
          accent: const Color(0xFF3B82F6),
          onTap: () => _openSourcePlaylists(
            '${source.label}歌单',
            () => source.playlists(limit: 30),
          ),
        ),
        HomeShortcutItem(
          icon: Icons.search_rounded,
          label: '搜索',
          accent: const Color(0xFF14B8A6),
          onTap: _openSearch,
        ),
        _localShortcut(),
      ];
    }
    if (_source.id != 'netease') {
      // 飞牛：排行榜 / 歌单 / 歌手 / 本地。
      // 排行榜、歌单、在线歌手来自 NAS 上的「音源增强」扩展（洛雪各平台）。
      // 自己建的歌单在资源库「歌单」里，不和在线歌单混在一页。
      final source = FeiniuSource.instance;
      return [
        HomeShortcutItem(
          icon: Icons.leaderboard_rounded,
          label: '排行榜',
          accent: const Color(0xFFEC4899),
          onTap: () => _openSourcePlaylists(
            '排行榜',
            source.toplists,
            emptyHint: '排行榜来自 NAS 上的「音源增强」扩展，装好并启用后这里会列出各平台榜单。',
            categoriesLoader: source.toplistCategories,
            categoryLoader: source.toplistsByPlatform,
          ),
        ),
        HomeShortcutItem(
          icon: Icons.queue_music_rounded,
          label: '歌单',
          accent: const Color(0xFF3B82F6),
          onTap: () => _openSourcePlaylists(
            '歌单',
            source.playlistsWithOnline,
            emptyHint: '前面是飞牛里自己的歌单，后面是音源增强里勾选的在线歌单。',
            categoriesLoader: source.playlistCategories,
            categoryLoader: source.onlinePlaylistsByPlatform,
          ),
        ),
        HomeShortcutItem(
          icon: Icons.people_rounded,
          label: '歌手',
          accent: const Color(0xFF14B8A6),
          onTap: () => _openSourcePlaylists('歌手', source.artists),
        ),
        _localShortcut(),
      ];
    }
    final source = NetEaseSource.instance;
    return [
      HomeShortcutItem(
        icon: Icons.wb_sunny_rounded,
        label: '每日推荐',
        accent: const Color(0xFFF97316),
        // 改成先出列表：这两个入口一点就是装一百多首的整队，要等好几秒才
        // 出声，期间界面毫无反应 —— 用户的原话是「点完它半天没反应，还以为
        // 死机了」。出列表是立刻的，而且 SourceFeedPage 只从你点中的位置往后
        // 解 25 首，比原来进来就解整队还省。
        onTap: () => _openSourceSongList('每日推荐', source.dailyRecommend),
      ),
      // 「私人FM」格按用户要求换成「本地」（2026-10-21）。
      // `NetEaseSource.personalFm()` 实现保留，要加回来补一个 HomeShortcutItem 即可。
      // 心动模式的入口按用户要求撤掉（2026-09-16）。
      // `NetEaseSource.heartbeatMode()` 和它那条接口链都留着 —— 实测是通的
      // （`/api/playmode/intelligence/list`，见它的注释），要加回来只是这里
      // 补一个 HomeShortcutItem 的事，别把下面的实现一起删了。
      HomeShortcutItem(
        icon: Icons.leaderboard_rounded,
        label: '排行榜',
        accent: const Color(0xFFEC4899),
        onTap: () => _openSourcePlaylists('排行榜', source.toplists),
      ),
      HomeShortcutItem(
        icon: Icons.queue_music_rounded,
        label: '歌单',
        accent: const Color(0xFF3B82F6),
        onTap: () => _openSourcePlaylists(
          '歌单',
          () => source.playlists(limit: 50),
          emptyHint: '登录网易云后这里是你的歌单；未登录时给的是推荐歌单。',
          // 只有网易云传这两个，所以只有它的歌单页会出现顶部分类条。
          // 「全部」走上面那个 loader（你的歌单 + 精品 + 热门混排），
          // 选了具体分类就只看那个分类的广场歌单。
          categoriesLoader: source.playlistCategoryGroups,
          categoryLoader: source.playlistsByCategory,
        ),
      ),
      _localShortcut(),
    ];
  }

  /// 打开「某个源的一次性歌曲列表」页。
  ///
  /// 首页那几个「一点就是一批歌」的入口都走这里（网易云每日推荐 / 私人FM，
  /// 酷狗每日推荐 / 私人漫游，以及没在播时点漫游大卡片）。
  ///
  /// 先出列表而不是直接起播，有两个好处：点下去**立刻**有反应（原来要等
  /// 几秒装完整队才出声，看着像卡死），以及 [SourceFeedPage] 只从你点中的
  /// 位置往后解 25 首，比进来就把整份解一遍省得多。
  void _openSourceSongList(
    String title,
    Future<List<SongEntity>> Function() loader,
  ) {
    Navigator.of(context).push(
      buildAppPageRoute<void>(
        (_) => SourceFeedPage(loader: loader, title: title),
      ),
    );
  }

  /// 刷新前清缓存：先 reset，再重新加载（酷狗的分类 id 缓存在 _playlistTagIds 里，
  /// reset 会把它一起清掉，下次进分类会重新拉）。
  Future<void> _resetAndReload(KugouSource source) async {
    source.reset();
  }

  void _openSourcePlaylists(
    String title,
    Future<List<SourcePlaylist>> Function() loader, {
    String? emptyHint,
    Future<Map<String, List<String>>> Function()? categoriesLoader,
    Future<List<SourcePlaylist>> Function(String cat)? categoryLoader,
    Future<List<SourcePlaylist>> Function(
      void Function(List<SourcePlaylist> partial) onPartial,
    )?
    progressiveLoader,
    Future<void> Function()? onRefresh,
  }) {
    Navigator.of(context).push(
      buildAppPageRoute<void>(
        (_) => SourcePlaylistsPage(
          title: title,
          loader: loader,
          emptyHint: emptyHint,
          categoriesLoader: categoriesLoader,
          categoryLoader: categoryLoader,
          progressiveLoader: progressiveLoader,
          onRefresh: onRefresh,
        ),
      ),
    );
  }

  // `_playSourceList`（一点就起播整队）已经删掉：首页那五个入口全改成先出
  // 列表了，它零调用点。它身上的两处防护也跟着没了必要 ——
  //   · 在途防抖（_playListBusy）：出列表是立刻的，不再有「连点各建一条
  //     120 首队列」这回事；点歌那步的防抖由 SourceFeedPage 的 _preparing 管。
  //   · 先截断再解析：SourceFeedPage 本来就只从点中的位置往后解 25 首，
  //     比「按队列上限截断再全解」更省。
  // 要恢复「一点就播」的话去 git 历史里翻，别照着记忆重写。

  /// 右上角搜索 → 合并搜索页。平台在那一页里点，不再跟着当前源走。
  void _openSearch() {
    Navigator.of(
      context,
    ).push(buildAppPageRoute<void>((_) => const UnifiedSearchPage()));
  }

  void _openSongsPage() {
    // 从首页「最新歌曲」进入：一次性按创建时间降序（不回写偏好，仅本次有效）
    Navigator.of(context).push(
      buildAppPageRoute<void>(
        (_) => const SongsPage(
          initialSortKey: 'duration',
          initialAscending: false,
        ),
      ),
    );
  }

  void _openRecentPage() =>
      Navigator.pushNamed(context, AppRoutes.listeningStats);

  // 收藏改成「本地为主」：所有源都走统一的本地收藏页（本地全部 + 当前源云端，
  // 带本地/云端标签），不再分飞牛云端页 / 其它源只读页。
  void _openFavoritePage() {
    Navigator.of(context).push(
      buildAppPageRoute<void>(
        (_) => const SourceFeedPage(kind: HomeFeed.favorites, title: '我的收藏'),
      ),
    );
  }

  /// 直接播放一个列表（收藏/最近播放）。列表为空时退回漫游随机播放。
  ///
  /// [source] 指定首页数据源：列表只是 10 首预览，播放时按队列上限
  /// 请求完整列表填充队列，而不是只播预览的 10 首。
  /// hero 大图按钮：正在放这首 hero 歌就切换播放/暂停，否则起播漫游。
  ///
  /// 「当前歌就是 hero」时也算在播：有些歌服务端给了地址但实际打不开，
  /// 播放器会停在那首上，此时再点就该换一首，而不是把同一首再放一遍
  /// ——之前就是这么卡住的，连点几次全是同一首。
  /// 上一次从大图起播的是哪首、什么时候。
  ///
  /// 播放失败时播放器会自动往后跳，于是「当前歌」已经不是大图那首了 ——
  /// 再点就又从头播同一首打不开的歌，表现成「怎么点都是这首、也换不掉」。
  /// 记一笔就能认出「刚放过、没响」这种情况。
  String? _lastRoamAttemptId;
  DateTime? _lastRoamAttemptAt;

  void _togglePlayRoam() {
    final hero = _heroSong;
    if (hero == null) {
      _playRoam();
      return;
    }
    // hero 就是当前这首（正在播、或刚暂停还在挽留窗口里）→ 这个按钮的语义
    // 就是播放/暂停。原来只判 isPlaying，于是暂停之后再点会掉进下面的
    // _playRoam()，表现是「暂停完再按不是继续，而是重开漫游」。
    final playingThis = _player.currentSongSignal.value?.id == hero.id;
    if (playingThis &&
        (_player.isPlayingSignal.value || _heroShowsNowPlaying)) {
      // 这一下如果是「暂停」，当场就开挽留窗口，不去赌 isPlaying 的监听
      // 和 Watch.builder 谁先跑。
      if (_player.isPlayingSignal.value) _startHeroLinger();
      unawaited(_player.togglePlayPause());
      return;
    }
    // 刚放过这首、到现在还没响 —— 地址多半是坏的，换一首而不是再放一遍。
    final justTried =
        _lastRoamAttemptId == hero.id &&
        _lastRoamAttemptAt != null &&
        DateTime.now().difference(_lastRoamAttemptAt!) <
            const Duration(seconds: 20);
    if (justTried && !_player.isPlayingSignal.value) {
      unawaited(_refreshRoam());
      return;
    }
    _lastRoamAttemptId = hero.id;
    _lastRoamAttemptAt = DateTime.now();
    _playRoam();
  }

  /// hero 大图当前是否正在播放。
  bool get _heroIsPlaying {
    final hero = _heroSong;
    if (hero == null) return false;
    if (!_player.isPlayingSignal.value) return false;
    return _player.currentSongSignal.value?.id == hero.id;
  }

  /// hero 卡上那首是不是播放器当前那首（**不看在播还是暂停**）。
  ///
  /// 卡片的实时歌词和进度条挂在这个条件上，而不是 [_heroIsPlaying]：
  /// 暂停时停在半首歌上很正常，那会儿歌词和进度照样该显示；反过来，
  /// 你在听别的歌时卡片绝不能显示这首的歌词 —— 那是错误信息。
  bool get _heroIsCurrentTrack {
    final hero = _heroSong;
    if (hero == null) return false;
    return _player.currentSongSignal.value?.id == hero.id;
  }

  /// 首页内容不足一屏时不让它滚动。
  ///
  /// 默认的 AlwaysScrollableScrollPhysics（RefreshIndicator 需要它才能下拉刷新）
  /// 会让内容明明没占满也能往上推，推上去漫游大图被裁掉一半、底下空一大块。
  /// ClampingScrollPhysics 只在真的超出一屏时才滚，同时保留下拉刷新。
  /// 首页的滚动手感。
  ///
  /// AlwaysScrollable 是 RefreshIndicator 的前提（内容不满一屏也要能下拉），
  /// 但它在 iOS 上默认带 Bouncing —— 内容明明没占满也能拽起来晃，就是
  /// 「首页还是可以滑动」。父级换成 Clamping：下拉刷新照常，多余的弹性没了。
  static const ScrollPhysics _homeScrollPhysics = AlwaysScrollableScrollPhysics(
    parent: ClampingScrollPhysics(),
  );

  /// 从首页歌曲行播放：队列用完整列表（若已拉过完整列表则直接复用）。
  void _playHomeSong(
    SongEntity song,
    List<SongEntity> preview,
    _HomePlaySource source,
  ) {
    unawaited(_playListWithFullFetch(preview, source, song: song));
  }

  /// 按队列长度上限请求完整列表填充队列后播放。
  ///
  /// 首页只展示前 10 首（轻量加载），点播放时才拉完整列表做队列：
  /// - [source] 决定走哪个 API（收藏/最近/最新歌曲）
  /// - 已有完整列表缓存（[fullCache]）时直接复用，避免重复请求
  Future<void> _playListWithFullFetch(
    List<SongEntity> preview,
    _HomePlaySource source, {
    SongEntity? song,
    int playIndex = 0,
    List<SongEntity>? fullCache,
  }) async {
    var queue = fullCache ?? preview;
    if (fullCache == null) {
      try {
        final limit = AppPlaybackQueueSettings.maxQueueLength.value;
        final full = await _fetchFullSource(source, limit);
        if (full.isNotEmpty) queue = full;
      } catch (e) {
        debugPrint('[HomePage] fetch full queue error: $e');
      }
    }
    if (!mounted) return;
    // 公网源的队列里可能夹着取不到地址的歌，会让整队卡住不动，起播前先
    // 批量筛一遍。飞牛的 prepareQueue 是原样返回，不用分支判断。
    //
    // 只筛点中那首往后的一段，剩下的等播到队尾再续：整队筛意味着为里面
    // 每首会员曲都问一次第三方音源，而且队列给到播放器之后，播放器还要
    // 为整队构建播放源 —— 两头都在放大请求量。
    final full = queue;
    final start = song != null
        ? full.indexWhere((s) => s.id == song.id)
        : playIndex.clamp(0, full.length - 1);
    final from = start < 0 ? 0 : start;
    // **只同步解要播的那一首**，其余后台补。原来同步解 25 首，没有会员的
    // 账号等于 25 首全过公益源、每首约 1 秒（同 songs_page / 搜索页）。
    queue = await _source.prepareQueue([full[from]]);
    if (!mounted) return;
    if (queue.isEmpty) {
      AppToast.showGlobal('这首取不到播放地址', type: ToastType.error);
      return;
    }
    var offset = from + 1;
    Future<List<SongEntity>> nextBatch() async {
      if (offset >= full.length) return const <SongEntity>[];
      final next = full.skip(offset).take(_backgroundBatch).toList();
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
    // 续接器必须在上面那句**之后**挂：playQueue 内部会先把 queueExtender
    // 清空，先挂就等于没挂。
    _player.queueExtender = nextBatch;
  }

  /// 请求某一数据源的完整列表（按队列上限）。
  Future<List<SongEntity>> _fetchFullSource(
    _HomePlaySource source,
    int limit,
  ) async {
    final kind = switch (source) {
      _HomePlaySource.favorites => HomeFeed.favorites,
      _HomePlaySource.recentHistory => HomeFeed.recentPlayed,
      _HomePlaySource.recentTracks => HomeFeed.latestSongs,
    };
    return _source.fullFeed(kind, limit: limit);
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop =
        Platform.isWindows || Platform.isMacOS || Platform.isLinux;
    return AppNavigationModeBuilder(
      builder: (context, useBottomNavigation) => AppPageScaffold(
        key: _scaffoldKey,
        extendBodyBehindAppBar: true,
        // 手机端：首页顶部的漫游大图已经在显示当前播放，底下再压一条迷你
        // 播放条就重复了，还把「最新歌曲」最后一行挡住，所以关掉（靠大图控制）。
        // 桌面端：用户要求放歌时首页也要有播放条（大图在侧，底部条才是统一的
        // 播放控制入口），这里打开，交给桌面外壳统一渲染。
        showMiniPlayer: isDesktop,
        appBar: AppTopBar(
          titleWidget: const HomeSourceSwitcher(),
          showBackButton: false,
          centerTitle: false,
          isRefreshing: _isRefreshing.value,
          leading: useBottomNavigation || AppLayoutSettings.tvMode.value
              ? null
              : IconButton(
                  icon: const Icon(Icons.menu_rounded),
                  onPressed: () => _scaffoldKey.currentState?.openDrawer(),
                ),
          backgroundColor: Colors.transparent,
          elevation: 0,
          actions: [
            IconButton(
              tooltip: '搜索',
              icon: const Icon(Icons.search_rounded),
              onPressed: _openSearch,
            ),
          ],
        ),
        drawer: useBottomNavigation
            ? null
            : SideMenu(
                onCloseDrawer: () => _scaffoldKey.currentState?.closeDrawer(),
              ),
        bottomNavIndex: useBottomNavigation ? 0 : null,
        onBottomNavTap: useBottomNavigation
            ? (index) => navigateToPrimaryDestination(context, index)
            : null,
        body: ValueListenableBuilder<bool>(
          valueListenable: AppLayoutSettings.effectiveTabletModeNotifier,
          builder: (context, effectiveTabletMode, _) {
            return _buildHomeBody(
              context,
              effectiveTabletMode,
              useBottomNavigation,
            );
          },
        ),
      ),
    );
  }

  /// 首页主体：平板/TV/Windows 用大屏五模块布局，手机端保持原滚动布局。
  Widget _buildHomeBody(
    BuildContext context,
    bool effectiveTabletMode,
    bool useBottomNavigation,
  ) {
    return Watch.builder(
      builder: (context) {
        if (_loading.value) {
          return const Center(child: CircularProgressIndicator());
        }
        final heroSong = _heroSong;
        // 本地收藏为空时，「本地收藏」栏改用当前源排行榜兜底（别空着）。
        final favIsFallback =
            _favoriteSongs.value.isEmpty && _favoriteFallback.value.isNotEmpty;
        final favShown = favIsFallback
            ? _favoriteFallback.value
            : _favoriteSongs.value;
        // 平板 / TV / Windows：大屏布局
        if (effectiveTabletMode) {
          return RefreshIndicator(
            onRefresh: () => _loadAll(forceRefresh: true),
            child: HomeLargeLayout(
              heroSong: heroSong,
              onPlayRoam: _togglePlayRoam,
              heroIsPlaying: _heroIsPlaying,
              onRefreshRoam: _refreshRoam,
              // 大布局（平板/TV/Windows）与手机版用同一套按源自适应的入口；
              // 飞牛那套（排行榜/歌单/歌手/本地）见 _shortcutItems()。
              shortcutItems: _shortcutItems(),
              onOpenRecent: _openRecentPage,
              playlists: _playlists.value,
              onOpenPlaylists: _openPlaylistsPage,
              onTapPlaylist: _openPlaylistDetail,
              recentAlbums: _recentAlbums.value,
              onOpenAlbums: () {
                Navigator.of(context).pushNamed(AppRoutes.albums);
              },
              onTapAlbum: _openAlbumDetail,
              recentTracks: _recentTracks.value,
              favoriteSongs: favShown,
              favoriteTitle: favIsFallback ? '热门榜单' : '我的收藏',
              onOpenSongs: _openSongsPage,
              onOpenFavorite: _openFavoritePage,
              onTapTrack: (song) => _playHomeSong(
                song,
                _recentTracks.value,
                _HomePlaySource.recentTracks,
              ),
              onLongPressTrack: _showSongDetail,
              onTapFavorite: (song) =>
                  _playHomeSong(song, favShown, _HomePlaySource.favorites),
            ),
          );
        }
        return RefreshIndicator(
          onRefresh: () => _loadAll(forceRefresh: true),
          child: ListView(
            physics: _homeScrollPhysics,
            // 底部留白按实际情况算，别再写死 160。首页已经关掉迷你播放条，
            // 写死的 160 会凭空多出一截可滚动的空白 —— 现象就是内容明明没
            // 占满一屏却能往上推，推上去漫游大图被裁掉一半、下面空一大块。
            padding: AppLayoutSettings.tvMode.value
                ? TvLayout.pagePadding()
                : EdgeInsets.fromLTRB(
                    20,
                    8,
                    20,
                    AppPageScaffold.scrollableBottomPadding(
                      context,
                      hasBottomNav: useBottomNavigation,
                      // 桌面开了迷你播放条，底部要留出它的高度，别挡住最后一行。
                      showMiniPlayer:
                          Platform.isWindows ||
                          Platform.isMacOS ||
                          Platform.isLinux,
                      // 默认的 24 是给「内容底下还要留口气」用的，首页内容
                      // 刚好卡在一屏边缘，这 24 就是还能挪一小段的原因。
                      minPadding: 8,
                    ),
                  ),
            children: [
              // 1. Hero Banner — 漫游/今日推荐，封面是绝对主角
              if (heroSong != null)
                // 自动轮播换歌时做交叉淡入淡出，避免大图硬切。
                AppContentFrame(
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 420),
                    child: KeyedSubtree(
                      key: ValueKey(heroSong.id),
                      child: _wrapHeroTap(
                        HomeHeroBanner(
                          song: heroSong,
                          label: _heroDisplayLabel,
                          onPlay: _togglePlayRoam,
                          isPlaying: _heroIsPlaying,
                          isCurrentTrack: _heroIsCurrentTrack,
                          onRefresh: _refreshRoam,
                          onArtworkTap: _heroArtworkTapped,
                          onPrevious: _heroPlayLongPressed,
                        ),
                      ),
                    ),
                  ),
                ),

              if (heroSong != null) const SizedBox(height: 16),

              // 1.5 快捷菜单（4×1）。四个入口跟着当前源走 —— 歌手/专辑/风格
              // 都是飞牛曲库的概念，换到网易云还摆在那儿点进去必然是空的。
              HomeShortcutMenu(items: _shortcutItems()),

              const SizedBox(height: 16),

              // 2. 功能入口 — 收藏 / 最近播放。只是入口，点进去再挑歌；
              // 卡片上的直接播放按钮去掉了。
              HomeQuickActions(
                actions: [
                  HomeQuickAction(
                    icon: Icons.history_rounded,
                    title: '最近播放',
                    accent: const Color(0xFF14B8A6),
                    onTap: _openRecentPage,
                  ),
                  HomeQuickAction(
                    icon: Icons.favorite_rounded,
                    title: '我的收藏',
                    accent: const Color(0xFFEC4899),
                    onTap: _openFavoritePage,
                  ),
                ],
              ),

              const SizedBox(height: 20),

              // 3.「我的歌单」区块已移除（2026-09-18）：上面的快捷方格里已经有
              // 「歌单」入口，点进去是同一份内容，首页再横排一遍是重复的。
              // 入口保留在方格里，这里不再渲染。

              // 4. 最新歌曲 — 紧凑竖排行列表
              if (_recentTracks.value.isNotEmpty) ...[
                HomeSectionHeader(title: '最新歌曲', onViewAll: _openSongsPage),
                AppContentFrame(
                  // 行自带卡片，卡片模式下别再套外框。
                  wrapsRows: true,
                  child: _CompactSongList(
                    songs: _recentTracks.value,
                    onTap: (song) => _playHomeSong(
                      song,
                      _recentTracks.value,
                      _HomePlaySource.recentTracks,
                    ),
                    onLongPress: _showSongDetail,
                  ),
                ),
                const SizedBox(height: 16),
              ],

              // 「最新专辑」区块已移除：首页上方的功能入口里已有「专辑」，
              // 底部再放一次重复。_recentAlbums 仍由大屏布局
              // （HomeLargeLayout）使用，故保留数据加载。

              // 空状态
              // 判空要把所有区块都算上。原来只看收藏 / 最近播放 / 专辑，
              // 网易云下这三样常常是空的（收藏没登录、专辑压根没有），
              // 于是明明大图和最新歌曲都有内容，底下还挂着「还没有数据」。
              if (_favoriteSongs.value.isEmpty &&
                  _recentSongs.value.isEmpty &&
                  _recentAlbums.value.isEmpty &&
                  _recentTracks.value.isEmpty &&
                  _playlists.value.isEmpty &&
                  heroSong == null)
                const _HomeEmptyState(text: '还没有数据，下拉刷新试试'),
            ],
          ),
        );
      },
    );
  }
}

// MARK: - 紧凑歌曲列表

/// 最新歌曲 — 紧凑竖排行列表（封面 44 + 两行文字 + 播放按钮）
class _CompactSongList extends StatelessWidget {
  final List<SongEntity> songs;
  final ValueChanged<SongEntity> onTap;
  final ValueChanged<SongEntity>? onLongPress;

  const _CompactSongList({
    required this.songs,
    required this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isTv = AppLayoutSettings.tvMode.value;
    final artworkSize = isTv ? 56.0 : 44.0;
    // 5 首：首页已经关掉迷你播放条（AppPageScaffold.showMiniPlayer: false），
    // 空出来的位置正好再放一行，不会被导航栏盖住。
    final displaySongs = songs.take(5).toList();
    return Column(
      children: List.generate(displaySongs.length, (i) {
        final song = displaySongs[i];
        final isLast = i == displaySongs.length - 1;
        return Padding(
          // 「逐行卡片」样式自带行间距，这里就不要再加 6，否则两处间距叠加。
          padding: EdgeInsets.only(
            bottom:
                (isLast ||
                    AppBackgroundSettings.contentFrameStyle.value ==
                        AppContentFrameStyle.cards)
                ? 0
                : 6,
          ),
          child: AppContentRow(
            isLast: isLast,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => onTap(song),
                onLongPress: onLongPress == null
                    ? null
                    : () => onLongPress!(song),
                child: Padding(
                  // TV 端加大行高与封面，方便遥控器聚焦。
                  padding: EdgeInsets.symmetric(
                    horizontal: isTv ? 12 : 6,
                    vertical: isTv ? 8 : 5,
                  ),
                  child: Row(
                    children: [
                      ArtworkWidget(
                        song: song,
                        size: artworkSize,
                        borderRadius: 10,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    song.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                if (song.isVip) const VipBadge(),
                              ],
                            ),
                            const SizedBox(height: 1),
                            Text(
                              song.artistDisplayName,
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
                      SongDownloadProgress(songId: song.id),
                      // 播放/暂停按钮：正在放这首时显示暂停图标，点它就暂停；
                      // 放的是别的歌（或没在放）就还是播放图标，点它播这首。
                      // 整行仍然可点 —— 点行是「播这首」，只有这个按钮带暂停语义。
                      Watch.builder(
                        builder: (context) {
                          final player = PlayerService.instance;
                          final isThis =
                              player.currentSongSignal.value?.id == song.id;
                          final playing =
                              isThis && player.isPlayingSignal.value;
                          return GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              if (isThis) {
                                unawaited(player.togglePlayPause());
                              } else {
                                onTap(song);
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 8,
                              ),
                              child: Icon(
                                playing
                                    ? Icons.pause_circle_outline_rounded
                                    : Icons.play_circle_outline_rounded,
                                size: 28,
                                color: playing
                                    ? scheme.primary
                                    : scheme.onSurfaceVariant.withValues(
                                        alpha: 0.6,
                                      ),
                              ),
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      }),
    );
  }
}

class _HomeEmptyState extends StatelessWidget {
  final String text;

  const _HomeEmptyState({required this.text});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 40),
      child: Center(
        child: Text(
          text,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}
