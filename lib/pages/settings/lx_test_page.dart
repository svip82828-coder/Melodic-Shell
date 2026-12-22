import 'package:flutter/material.dart';

import '../../app/services/lxscript/lx_source_manager.dart';
import '../../app/services/player_service.dart';
import '../../app/services/source/music_source_registry.dart';
import '../../app/state/song_source.dart';
import '../../app/state/song_state.dart';
import '../../components/index.dart';

/// 一个可测平台。
class _Pf {
  const _Pf(this.code, this.sourceId, this.short, this.accent);

  final String code;
  final String sourceId;
  final String short;
  final Color accent;
}

const List<_Pf> _platforms = [
  _Pf('kg', 'kugou', '酷狗', Color(0xFF4A90FF)),
  _Pf('kw', 'kuwo', '酷我', Color(0xFFFF9838)),
  _Pf('wy', 'netease', '网易', Color(0xFFF2544B)),
  _Pf('tx', 'qq', '扣扣', Color(0xFF16B37A)),
  _Pf('mg', 'migu', '咪咕', Color(0xFFE060B8)),
];

/// 音质档位列。
class _Tier {
  const _Tier(this.id, this.label, this.rank);

  final String id;
  final String label;

  /// 档位高低（0=128k … 4=master），用来判断拿到的文件是否真达到这一档。
  final int rank;
}

const List<_Tier> _tiers = [
  _Tier('128k', 'MP3', 0),
  _Tier('320k', 'HQ', 1),
  _Tier('flac', 'FLAC', 2),
  _Tier('flac24bit', 'Hi-Res', 3),
  _Tier('master', 'Master', 4),
];

/// 按文件实际码率认档位：母带 / Hi-Res / 无损 / 高品 / 标准。
int _rankOfKbps(int kbps) {
  if (kbps >= 1800) return 4;
  if (kbps >= 1100) return 3;
  if (kbps >= 600) return 2;
  if (kbps >= 240) return 1;
  return 0;
}

class _PfResult {
  _PfResult(this.pf);

  final _Pf pf;
  bool testing = true;
  String? error;

  /// 档位 id → 该档是否**验证**通过（拿到的文件码率真达到这一档）。
  final Map<String, bool> tierOk = {};

  /// 档位 id → 该档拿到的文件大小（字节）。
  final Map<String, int> tierSize = {};

  String? bestUrl;
  String? bestQuality;
  int bestSize = 0;

  bool get anyOk => tierOk.values.any((e) => e);
}

/// 音源测试页：平台 × 音质档位矩阵，看每个平台每一档能不能取到地址。
/// 只测**用户自己导入的脚本**（内置的爱酷/万象、聆澜/CIT 等内置链不参与）。
class LxTestPage extends StatefulWidget {
  const LxTestPage({super.key});

  @override
  State<LxTestPage> createState() => _LxTestPageState();
}

class _LxTestPageState extends State<LxTestPage> {
  final Set<String> _sel = {};
  final Map<String, _PfResult> _results = {};
  final Map<String, int> _labelCounts = {};

  bool get _running => _results.values.any((r) => r.testing);

  @override
  void initState() {
    super.initState();
    _sel.addAll(const ['kg', 'kw', 'wy', 'tx']);
    final song = PlayerService.instance.currentSong.value;
    final code = song == null ? null : _codeOf(song.id);
    if (code != null) _sel.add(code);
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
    List<SongEntity> found;
    try {
      found = await source.search(keyword, limit: 10);
    } catch (_) {
      found = const [];
    }
    if (found.isEmpty) return null;
    // 挑最像的一首：标题相同/包含 + 歌手对得上 + 时长接近，别拿错版本去测。
    final wantTitle = song.title.trim().toLowerCase();
    final wantArtist = song.artistDisplayName.trim().toLowerCase();
    final wantMs = song.durationMs ?? 0;
    var best = found.first;
    var bestScore = -1e9;
    for (final cand in found) {
      final t = cand.title.trim().toLowerCase();
      final a = cand.artistDisplayName.trim().toLowerCase();
      var score = 0.0;
      if (t == wantTitle) {
        score += 6;
      } else if (t.contains(wantTitle) || wantTitle.contains(t)) {
        score += 2;
      }
      if (wantArtist.isNotEmpty && a.isNotEmpty) {
        if (a == wantArtist) {
          score += 4;
        } else if (a.contains(wantArtist) || wantArtist.contains(a)) {
          score += 2;
        }
      }
      final cm = cand.durationMs ?? 0;
      if (wantMs > 0 && cm > 0) {
        final diff = (cm - wantMs).abs() / 1000.0;
        if (diff <= 3) {
          score += 3;
        } else if (diff <= 8) {
          score += 1;
        } else {
          score -= 1;
        }
      }
      if (score > bestScore) {
        bestScore = score;
        best = cand;
      }
    }
    final decoded = _decode(pf.code, best.id);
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
    final hasUserScript = LxSourceManager.instance
        .list()
        .any((m) => m.enabled && !LxSourceManager.isBuiltinId(m.id));
    if (!hasUserScript) {
      AppToast.show(context, '没有启用的音源脚本（只测你导入的脚本）');
      return;
    }
    setState(() {
      _results.clear();
      _labelCounts.clear();
      for (final pf in _platforms.where((p) => _sel.contains(p.code))) {
        _results[pf.code] = _PfResult(pf);
      }
    });
    await Future.wait(_results.values.map(_testOne));
  }

  Future<void> _testOne(_PfResult r) async {
    final song = PlayerService.instance.currentSong.value;
    if (song == null) return;
    final id = await _idFor(r.pf, song);
    if (!mounted) return;
    if (id == null) {
      setState(() {
        r.testing = false;
        r.error = '没搜到';
      });
      return;
    }
    final durationMs = song.durationMs ?? 0;
    String? bestQuality;
    int bestRank = -1;
    for (final tier in _tiers) {
      // 只测「用户自己导入的」脚本（内置的爱酷/万象不参与），逐档问一遍。
      List<LxTestRow> rows;
      try {
        rows = await LxSourceManager.instance.testRows(
          platform: r.pf.code,
          songId: id,
          quality: tier.id,
          name: song.title,
          singer: song.artistDisplayName,
        );
      } catch (_) {
        rows = const [];
      }
      // 拿到地址不算数：按实际文件大小算码率，确认真的到了这一档；
      // 一个脚本给的地址不够档就看下一个脚本的行，别急着判 ✗。
      var ok = false;
      var size = 0;
      String? hitName;
      for (final row in rows) {
        if (!row.ok) continue;
        final candSize = row.size;
        var candOk = false;
        if (durationMs <= 0) {
          candOk = true;
        } else if (candSize > 0) {
          final kbps = (candSize * 8 / durationMs).round();
          candOk = _rankOfKbps(kbps) >= tier.rank;
        }
        if (candOk) {
          ok = true;
          size = candSize;
          hitName = row.name;
          break;
        }
      }
      if (ok && hitName != null) {
        _labelCounts[hitName] = (_labelCounts[hitName] ?? 0) + 1;
      }
      if (ok && tier.rank >= bestRank) {
        bestRank = tier.rank;
        bestQuality = tier.id;
      }
      if (!mounted) return;
      setState(() {
        r.tierOk[tier.id] = ok;
        if (ok && size > 0) r.tierSize[tier.id] = size;
      });
    }
    if (!mounted) return;
    setState(() {
      r.testing = false;
      r.bestQuality = bestQuality;
      if (bestQuality != null) r.bestSize = r.tierSize[bestQuality] ?? 0;
    });
  }

  String _durationText(int? ms) {
    if (ms == null || ms <= 0) return '--:--';
    final total = ms ~/ 1000;
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  String _srcLabel() {
    if (_labelCounts.isEmpty) return '';
    final entries = _labelCounts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries.first.key;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AppPageScaffold(
      appBar: const AppTopBar(title: '音源测试', showBackButton: true),
      showMiniPlayer: false,
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16,
          10,
          16,
          AppPageScaffold.scrollableBottomPadding(
            context,
            showMiniPlayer: false,
          ),
        ),
        children: [
          _platformCard(scheme),
          const SizedBox(height: 14),
          if (_results.isNotEmpty) _resultCard(scheme),
        ],
      ),
    );
  }

  Widget _platformCard(ColorScheme scheme) {
    final rows = <List<_Pf>>[_platforms.sublist(0, 3), _platforms.sublist(3)];
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '选择测试平台',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '已选 ${_sel.length}/${_platforms.length}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: scheme.primary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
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
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: FilledButton.icon(
              onPressed: _running ? null : _run,
              icon: _running
                  ? SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: scheme.onPrimary,
                      ),
                    )
                  : const Icon(Icons.refresh_rounded, size: 20),
              label: Text(
                _running ? '测试中…' : '重新测试',
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tile(_Pf pf, ColorScheme scheme) {
    final on = _sel.contains(pf.code);
    final accent = pf.accent;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => setState(() {
        if (!_sel.remove(pf.code)) _sel.add(pf.code);
        _results.removeWhere((k, _) => !_sel.contains(k));
      }),
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: on ? accent.withValues(alpha: 0.10) : Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: on
                ? accent.withValues(alpha: 0.45)
                : scheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
        child: Row(
          children: [
            _checkBox(on, scheme),
            const SizedBox(width: 6),
            Image.asset(
              MusicSourceRegistry.instance.byId(pf.sourceId).assetIcon,
              width: 18,
              height: 18,
              errorBuilder: (_, _, _) => const SizedBox(width: 18, height: 18),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                pf.short,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                  color: scheme.onSurface,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _checkBox(bool on, ColorScheme scheme) {
    if (on) {
      return Container(
        width: 18,
        height: 18,
        decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
        alignment: Alignment.center,
        child: const Icon(Icons.check_rounded, size: 13, color: Colors.white),
      );
    }
    return Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: scheme.outline.withValues(alpha: 0.6),
          width: 1.4,
        ),
      ),
    );
  }

  Widget _pill(String text, Color fg, Color bg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }

  Widget _resultCard(ColorScheme scheme) {
    final song = PlayerService.instance.currentSong.value;
    final okCount = _results.values.where((r) => r.anyOk).length;
    final src = _srcLabel();
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.bolt_rounded, size: 19, color: scheme.primary),
              const SizedBox(width: 6),
              Text(
                '测试结果',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
              const Spacer(),
              InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: () => setState(_results.clear),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.close_rounded,
                    size: 20,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              _pill(
                _running
                    ? '测试中…'
                    : (src.isEmpty ? '测试源：无' : '测试源：$src'),
                scheme.primary,
                scheme.primary.withValues(alpha: 0.10),
              ),
              _pill(
                _running ? '检测中…' : '检测完成 · $okCount 平台成功',
                const Color(0xFF128C58),
                const Color(0xFFE8F7F0),
              ),
            ],
          ),
          if (song != null) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: ArtworkWidget(song: song, size: 56, borderRadius: 10),
                ),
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
                        style: TextStyle(
                          fontSize: 15,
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
                          fontSize: 12.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '时长 ${_durationText(song.durationMs)}',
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
          const SizedBox(height: 12),
          _table(scheme),
        ],
      ),
    );
  }

  Widget _table(ColorScheme scheme) {
    Widget head(
      String s, {
      int flex = 1,
      Alignment align = Alignment.center,
    }) {
      return Expanded(
        flex: flex,
        child: Align(
          alignment: align,
          child: Text(
            s,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              head('平台', flex: 15, align: Alignment.centerLeft),
              for (final t in _tiers) head(t.label, flex: 13),
            ],
          ),
        ),
        for (final r in _results.values) _row(r, scheme),
      ],
    );
  }

  Widget _row(_PfResult r, ColorScheme scheme) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 15,
            child: Row(
              children: [
                Image.asset(
                  MusicSourceRegistry.instance.byId(r.pf.sourceId).assetIcon,
                  width: 18,
                  height: 18,
                  errorBuilder: (_, _, _) =>
                      const SizedBox(width: 18, height: 18),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    r.pf.short,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
          for (final t in _tiers)
            Expanded(
              flex: 13,
              child: Align(
                alignment: Alignment.center,
                child: r.error != null
                    ? Text(
                        '—',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      )
                    : (r.tierOk.containsKey(t.id)
                        ? _cell(r, t, scheme)
                        : Text(
                            '…',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          )),
              ),
            ),
        ],
      ),
    );
  }

  /// 档位格子：上面 ✓/✕，验证通过的下面写上实际拿到的大小。
  Widget _cell(_PfResult r, _Tier tier, ColorScheme scheme) {
    final ok = r.tierOk[tier.id] == true;
    final size = r.tierSize[tier.id] ?? 0;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _mark(ok),
        if (ok && size > 0)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              '${(size / 1048576).toStringAsFixed(1)}MB',
              maxLines: 1,
              style: TextStyle(
                fontSize: 9,
                height: 1,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }

  Widget _mark(bool ok) {
    return Text(
      ok ? '✓' : '✕',
      style: TextStyle(
        fontSize: 14,
        height: 1.1,
        fontWeight: FontWeight.w700,
        color: ok ? const Color(0xFF22A06B) : const Color(0xFFE5484D),
      ),
    );
  }
}
