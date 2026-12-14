import 'package:flutter/material.dart';

import '../../app/services/lxscript/lx_source_manager.dart';
import '../../app/services/player_service.dart';
import '../../app/services/source/music_source_registry.dart';
import '../../app/state/song_source.dart';
import '../../app/state/song_state.dart';
import '../../components/index.dart';

/// 一个可测平台。
class _Pf {
  const _Pf(this.code, this.sourceId, this.short);

  final String code;
  final String sourceId;
  final String short;
}

const List<_Pf> _platforms = [
  _Pf('kg', 'kugou', '酷狗'),
  _Pf('kw', 'kuwo', '酷我'),
  _Pf('wy', 'netease', '网易'),
  _Pf('tx', 'qq', '扣扣'),
  _Pf('mg', 'migu', '咪咕'),
];

class _PfResult {
  _PfResult(this.pf);

  final _Pf pf;
  bool testing = true;
  String? error;
  List<LxTestRow> rows = const [];

  int get okCount => rows.where((r) => r.ok).length;

  LxTestRow? get best {
    for (final r in rows) {
      if (r.ok) return r;
    }
    return null;
  }

  bool get ok => !testing && error == null && best != null;
}

/// 音源脚本「音源测试」页。
///
/// 勾 1 个平台 = 单源：按脚本逐行给出格式 / 大小 / 延迟 / 状态。
/// 勾多个平台 = 多源：平台 × 脚本 矩阵，只看每个平台有没有取到地址。
class LxTestPage extends StatefulWidget {
  const LxTestPage({super.key});

  @override
  State<LxTestPage> createState() => _LxTestPageState();
}

class _LxTestPageState extends State<LxTestPage> {
  final _mgr = LxSourceManager.instance;
  final Set<String> _sel = {};
  final Map<String, _PfResult> _results = {};

  bool get _running => _results.values.any((r) => r.testing);

  /// 已经测出来的脚本名（矩阵的列），按首次出现顺序。
  List<String> get _scriptNames {
    final seen = <String>[];
    for (final r in _results.values) {
      for (final row in r.rows) {
        if (!seen.contains(row.name)) seen.add(row.name);
      }
    }
    return seen;
  }

  @override
  void initState() {
    super.initState();
    final song = PlayerService.instance.currentSong.value;
    final code = song == null ? null : _codeOf(song.id);
    _sel.add(code ?? 'kg');
  }

  String? _codeOf(String id) {
    switch (SongSource.fromSongId(id)) {
      case SongSource.kugou:
        return 'kg';
      case SongSource.kuwo:
        return 'kw';
      case SongSource.netease:
        return 'wy';
      case SongSource.qq:
        return 'tx';
      case SongSource.migu:
        return 'mg';
      default:
        return null;
    }
  }

  String? _decode(String code, String songId) {
    switch (code) {
      case 'kg':
        return SongSource.decodeKugou(songId);
      case 'kw':
        return SongSource.decodeKuwo(songId);
      case 'wy':
        return SongSource.decodeNetease(songId)?.toString();
      case 'tx':
        return SongSource.decodeQQ(songId);
      case 'mg':
        return SongSource.decodeMigu(songId);
    }
    return null;
  }

  Future<String?> _idFor(_Pf pf, SongEntity song) async {
    if (_codeOf(song.id) == pf.code) {
      final direct = _decode(pf.code, song.id);
      if (direct != null && direct.isNotEmpty) return direct;
    }
    final source = MusicSourceRegistry.instance.byId(pf.sourceId);
    final keyword = '${song.title} ${song.artistDisplayName}'.trim();
    final found = await source.search(keyword, limit: 3);
    if (found.isEmpty) return null;
    final decoded = _decode(pf.code, found.first.id);
    if (decoded == null || decoded.isEmpty) return null;
    return decoded;
  }

  Future<void> _run() async {
    if (_running) return;
    final song = PlayerService.instance.currentSong.value;
    if (song == null) {
      AppToast.show(context, '先播一首歌，再来测');
      return;
    }
    if (_sel.isEmpty) {
      AppToast.show(context, '至少选一个平台');
      return;
    }
    setState(() {
      _results.clear();
      for (final pf in _platforms.where((p) => _sel.contains(p.code))) {
        _results[pf.code] = _PfResult(pf);
      }
    });

    await Future.wait(
      _results.values.map((r) async {
        final id = await _idFor(r.pf, song);
        if (!mounted) return;
        if (id == null) {
          setState(() {
            r.testing = false;
            r.error = '没搜到';
          });
          return;
        }
        final rows = await _mgr.testRows(
          platform: r.pf.code,
          songId: id,
          name: song.title,
          singer: song.artistDisplayName,
        );
        if (!mounted) return;
        setState(() {
          r.testing = false;
          r.rows = rows;
        });
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AppPageScaffold(
      appBar: const AppTopBar(title: '音源测试', showBackButton: true),
      showMiniPlayer: false,
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          14,
          6,
          14,
          AppPageScaffold.scrollableBottomPadding(
            context,
            showMiniPlayer: false,
          ),
        ),
        children: [
          _platformCard(scheme),
          const SizedBox(height: 12),
          if (_results.isNotEmpty) _resultCard(scheme),
        ],
      ),
    );
  }

  Widget _platformCard(ColorScheme scheme) {
    final rows = <List<_Pf>>[_platforms.sublist(0, 3), _platforms.sublist(3)];
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            Row(
              children: [
                for (var j = 0; j < 3; j++) ...[
                  if (j > 0) const SizedBox(width: 10),
                  Expanded(
                    child: j < rows[i].length
                        ? _tile(rows[i][j], scheme)
                        : const SizedBox.shrink(),
                  ),
                ],
              ],
            ),
          ],
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _running ? null : _run,
              child: Text(
                _results.isEmpty ? '开始测试' : (_running ? '测试中…' : '重新测试'),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tile(_Pf pf, ColorScheme scheme) {
    final on = _sel.contains(pf.code);
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => setState(() {
        if (!_sel.remove(pf.code)) _sel.add(pf.code);
      }),
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 9),
        decoration: BoxDecoration(
          color: on ? scheme.primary.withValues(alpha: 0.06) : scheme.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: on
                ? scheme.primary.withValues(alpha: 0.35)
                : scheme.outlineVariant,
          ),
        ),
        child: Row(
          children: [
            Icon(
              on ? Icons.check_circle : Icons.circle_outlined,
              size: 17,
              color: on ? scheme.primary : scheme.outline,
            ),
            const SizedBox(width: 6),
            Image.asset(
              MusicSourceRegistry.instance.byId(pf.sourceId).assetIcon,
              width: 15,
              height: 15,
              errorBuilder: (_, _, _) => const SizedBox(width: 15, height: 15),
            ),
            const SizedBox(width: 5),
            Expanded(
              child: Text(
                pf.short,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  color: scheme.onSurface,
                  fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 标题右侧那串状态：这一轮**用的是哪些音源（脚本）**。
  String _summaryText() {
    if (_running) return '测试中…';
    final names = _scriptNames;
    if (names.isEmpty) return '没有启用的脚本';
    if (names.length == 1) return '测试源：${names.first}';
    return '测试源：${names.length} 个音源';
  }

  Widget _resultCard(ColorScheme scheme) {
    final song = PlayerService.instance.currentSong.value;
    return Container(
      padding: const EdgeInsets.fromLTRB(13, 12, 13, 4),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.bolt_rounded, size: 17, color: scheme.primary),
              const SizedBox(width: 7),
              Text(
                '测试结果',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  _summaryText(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: scheme.primary,
                  ),
                ),
              ),
              const Spacer(),
              InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: () => setState(_results.clear),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          if (song != null) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(9),
                  child: ArtworkWidget(song: song, size: 44, borderRadius: 9),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        song.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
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
              ],
            ),
          ],
          const SizedBox(height: 8),
          _table(scheme),
        ],
      ),
    );
  }

  /// 结果表：
  /// - 1 个脚本 → 平台 / 脚本 / 格式 / 大小 / 延迟 / 状态
  /// - ≥2 个脚本 → 平台 / 每个脚本一列 / 大小 / 格式
  ///
  /// 用 Row + Expanded 而不是 Table：横线挂在整行容器上，一定是通的一条。
  Widget _table(ColorScheme scheme) {
    final names = _scriptNames;
    if (names.isEmpty) {
      final first = _results.values.first;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Text(
          _running ? '测试中…' : (first.error ?? '没有启用的脚本'),
          style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
        ),
      );
    }
    final single = names.length == 1;

    Widget head(
      String s, {
      int flex = 1,
      Alignment align = Alignment.centerLeft,
    }) {
      return Expanded(
        flex: flex,
        child: Align(
          alignment: align,
          child: Text(
            s,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.only(bottom: 7),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.55),
              ),
            ),
          ),
          child: Row(
            children: [
              head('平台', flex: 13),
              for (final n in names) head(n, flex: 9, align: Alignment.center),
              if (single)
                head('大小', flex: 10, align: Alignment.centerLeft),
              head(
                '格式',
                flex: 10,
                align: single ? Alignment.centerLeft : Alignment.centerRight,
              ),
              if (single) head('延迟', flex: 10),
              if (single) head('状态', flex: 12),
            ],
          ),
        ),
        for (final r in _results.values) _row(r, names, single, scheme),
      ],
    );
  }

  Widget _row(
    _PfResult r,
    List<String> names,
    bool single,
    ColorScheme scheme,
  ) {
    final best = r.best;
    final fmt = (best?.format ?? '').toUpperCase();
    final size = best?.size ?? 0;
    final ms = best?.ms;

    Widget cellText(
      String s, {
      int flex = 1,
      TextAlign align = TextAlign.left,
      Color? color,
    }) {
      return Expanded(
        flex: flex,
        child: Text(
          s,
          textAlign: align,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            color: color ?? scheme.onSurfaceVariant,
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.55),
          ),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 13,
            child: Row(
              children: [
                Image.asset(
                  MusicSourceRegistry.instance.byId(r.pf.sourceId).assetIcon,
                  width: 17,
                  height: 17,
                  errorBuilder: (_, _, _) =>
                      const SizedBox(width: 17, height: 17),
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    r.pf.short,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
          for (final n in names)
            Expanded(
              flex: 9,
              child: Align(
                alignment: Alignment.center,
                child: r.testing
                    ? Text(
                        '…',
                        style: TextStyle(
                          fontSize: 13,
                          color: scheme.onSurfaceVariant,
                        ),
                      )
                    : _mark(r.rows.any((x) => x.name == n && x.ok)),
              ),
            ),
          if (single)
            cellText(
              (!r.testing && size > 0)
                  ? '${(size / 1024 / 1024).toStringAsFixed(1)} MB'
                  : '—',
              flex: 10,
            ),
          if (single)
            cellText((!r.testing && fmt.isNotEmpty) ? fmt : '—', flex: 10)
          else
            Expanded(
              flex: 10,
              child: Align(
                alignment: Alignment.centerRight,
                child: (!r.testing && fmt.isNotEmpty)
                    ? _fmtChip(fmt)
                    : Text(
                        '—',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
              ),
            ),
          if (single)
            cellText((!r.testing && ms != null) ? '$ms ms' : '—', flex: 10),
          if (single)
            Expanded(
              flex: 12,
              child: Align(
                alignment: Alignment.centerLeft,
                child: r.testing
                    ? Text(
                        '…',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      )
                    : Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: r.ok
                              ? const Color(0xFFE8F7F0)
                              : const Color(0xFFFDECEC),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          r.ok ? '✓ 已获取' : '无地址',
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: r.ok
                                ? const Color(0xFF128C58)
                                : const Color(0xFFC0392B),
                          ),
                        ),
                      ),
              ),
            ),
        ],
      ),
    );
  }

  /// 圆形勾/叉：绿底白勾、红底白叉，和图里一致。
  Widget _mark(bool hit) {
    return Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: hit ? const Color(0xFFCFEEDD) : const Color(0xFFFADADA),
      ),
      alignment: Alignment.center,
      child: Text(
        hit ? '✓' : '✕',
        style: TextStyle(
          fontSize: 11,
          height: 1,
          fontWeight: FontWeight.w700,
          color: hit ? const Color(0xFF128C58) : const Color(0xFFC0392B),
        ),
      ),
    );
  }

  /// 格式小胶囊：FLAC 蓝、MP3 橙、其它灰。
  Widget _fmtChip(String fmt) {
    final Color bg;
    final Color fg;
    switch (fmt) {
      case 'MP3':
        bg = const Color(0xFFFCEEDD);
        fg = const Color(0xFFB4691C);
        break;
      case 'FLAC':
        bg = const Color(0xFFE8F0FE);
        fg = const Color(0xFF2F6BD8);
        break;
      default:
        bg = const Color(0xFFF1F2F4);
        fg = const Color(0xFF667085);
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        fmt,
        maxLines: 1,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: fg),
      ),
    );
  }
}
