import 'package:flutter/material.dart';

import '../../app/router/app_page_route.dart';
import '../../app/services/kugou/kugou_playback_service.dart';
import '../../app/services/kuwo/kuwo_playback_service.dart';
import '../../app/services/lxscript/lx_source_manager.dart';
import '../../app/services/migu/migu_playback_service.dart';
import '../../app/services/netease/netease_playback_service.dart';
import '../../app/services/qq/qq_playback_service.dart';
import '../../app/services/unblock/unblock_source.dart';
import '../../components/index.dart';
import 'lx_source_page.dart';

class UnblockSourcePage extends StatefulWidget {
  const UnblockSourcePage({super.key});

  @override
  State<UnblockSourcePage> createState() => _UnblockSourcePageState();
}

class _UnblockSourcePageState extends State<UnblockSourcePage> {
  final _service = UnblockSourceService.instance;
  final _qualityController = TextEditingController();

  bool _testing = false;

  bool _switchesOpen = false;

  String? _result;
  bool _resultOk = false;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  Future<void> _restore() async {
    await _service.load();
    await LxSourceManager.instance.ensureLoaded();
    if (!mounted) return;
    final cfg = _service.config.value;
    _qualityController.text = cfg.quality;
    setState(() {});
  }

  @override
  void dispose() {
    _qualityController.dispose();
    super.dispose();
  }

  static const List<(String, String, String)> _qualityPresets = [
    ('128k', '流畅', '128 kbps，省流量'),
    ('320k', '标准', '320 kbps'),
    ('flac', '无损', 'FLAC，默认；取不到会自动退回 320k'),
    ('flac24bit', 'Hi-Res', '24bit 母带，货最少'),
  ];

  UnblockSourceConfig _currentConfig() => UnblockSourceConfig(
    quality: _qualityController.text.trim().isEmpty
        ? 'flac'
        : _qualityController.text.trim(),
    enabled: true,
  );

  String _qualityLabel() {
    final current = _qualityController.text.trim();
    for (final (value, name, _) in _qualityPresets) {
      if (value == current) return '$name（$value）';
    }
    return current.isEmpty ? '无损（flac）' : '自定义（$current）';
  }

  Future<void> _pickQuality() async {
    final current = _qualityController.text.trim();
    final isPreset = _qualityPresets.any((e) => e.$1 == current);
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                '选择音质',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
              ),
            ),
            for (final (value, name, desc) in _qualityPresets)
              ListTile(
                title: Text(name),
                subtitle: Text(desc),
                trailing: current == value
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => Navigator.pop(context, value),
              ),
            ListTile(
              title: const Text('自定义'),
              subtitle: Text(
                isPreset || current.isEmpty ? '自己填写音质参数' : '当前：$current',
              ),
              trailing: !isPreset && current.isNotEmpty
                  ? const Icon(Icons.check_rounded)
                  : null,
              onTap: () => Navigator.pop(context, '__custom__'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == '__custom__') {
      await _editCustomQuality();
      return;
    }
    setState(() => _qualityController.text = picked);
  }

  Future<void> _editCustomQuality() async {
    final controller = TextEditingController(text: _qualityController.text);
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('自定义音质'),
        content: TextField(
          controller: controller,
          autofocus: true,
          autocorrect: false,
          decoration: const InputDecoration(
            hintText: '例如 320k / flac / 999',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result == null || result.isEmpty || !mounted) return;
    setState(() => _qualityController.text = result);
  }

  Future<void> _save() async {
    await _service.save(_currentConfig());
    _clearResolvedCaches();
    if (!mounted) return;
    AppToast.show(context, '已保存');
  }

  void _clearResolvedCaches() {
    QQPlaybackService.instance.clear();
    KugouPlaybackService.instance.clear();
    KuwoPlaybackService.instance.clear();
    MiguPlaybackService.instance.clear();
    NetEasePlaybackService.instance.clear();
    LxSourceManager.instance.resetForConfigChange();
  }

  Future<void> _test() async {
    await _service.save(_currentConfig());
    _clearResolvedCaches();
    setState(() {
      _testing = true;
      _result = null;
    });
    final url = await _service.resolve(platform: 'wy', songId: '347230');
    if (!mounted) return;
    setState(() {
      _testing = false;
      _resultOk = url != null;
      _result = url != null
          ? '连接成功，已取到播放地址'
          : '未取到地址。请确认已开启脚本音源并导入可用脚本；'
                '也可能只是这首歌上游没货，换首歌再试。详情见「查看日志」';
    });
  }

  Widget _collapsible({
    required String title,
    required IconData icon,
    required String collapsedSubtitle,
    required bool expanded,
    required VoidCallback onToggle,
    required List<Widget> children,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return AppSettingSection(
      children: [
        AppSettingTile(
          title: title,
          subtitle: expanded ? '收起' : collapsedSubtitle,
          leading: Icon(icon, size: 22, color: scheme.primary),
          trailing: AnimatedRotation(
            turns: expanded ? 0.25 : 0,
            duration: const Duration(milliseconds: 180),
            child: const Icon(Icons.chevron_right_rounded),
          ),
          onTap: onToggle,
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          alignment: Alignment.topCenter,
          child: expanded
              ? Column(children: children)
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AppPageScaffold(
      appBar: const AppTopBar(title: '音源'),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16,
          12,
          16,
          AppPageScaffold.scrollableBottomPadding(context),
        ),
        children: [
          _collapsible(
            title: '音源开关',
            icon: Icons.power_settings_new_rounded,
            collapsedSubtitle:
                UnblockSourceService.instance.preferLxEnabled.value
                ? '脚本音源已开启'
                : '脚本音源已关闭',
            expanded: _switchesOpen,
            onToggle: () => setState(() => _switchesOpen = !_switchesOpen),
            children: [
              ListenableBuilder(
                listenable: Listenable.merge([
                  UnblockSourceService.instance.preferLxEnabled,
                  LxSourceManager.instance.revision,
                ]),
                builder: (context, _) {
                  final on =
                      UnblockSourceService.instance.preferLxEnabled.value;
                  return AppSettingSwitchTile(
                    title: '开启脚本音源',
                    value: on,
                    onChanged: (v) async {
                      await UnblockSourceService.instance.setPreferLxEnabled(v);
                      if (mounted) setState(() {});
                    },
                  );
                },
              ),
              ListenableBuilder(
                listenable:
                    UnblockSourceService.instance.cellularDowngradeEnabled,
                builder: (context, _) {
                  final on = UnblockSourceService
                      .instance
                      .cellularDowngradeEnabled
                      .value;
                  return AppSettingSwitchTile(
                    title: '开启弱网优化',
                    value: on,
                    onChanged: UnblockSourceService
                        .instance
                        .setCellularDowngradeEnabled,
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 16),
          AppSettingSection(
            children: [
              AppSettingTile(
                title: '选择音质',
                subtitle: _qualityLabel(),
                leading: Icon(
                  Icons.tune_rounded,
                  size: 22,
                  color: scheme.primary,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: _pickQuality,
              ),
            ],
          ),
          const SizedBox(height: 16),
          AppSettingSection(
            children: [
              AppSettingTile(
                leading: Icon(
                  Icons.code_rounded,
                  size: 22,
                  color: scheme.primary,
                ),
                title: '脚本音源',
                subtitle: 'Js 脚本文件配置',
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(
                  context,
                ).push(buildAppPageRoute((_) => const LxSourcePage())),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: FilledButton.tonal(
                  onPressed: _testing ? null : _save,
                  style: FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  child: const Text('保存'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  onPressed: _testing ? null : _test,
                  style: FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  child: _testing
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('测试'),
                ),
              ),
            ],
          ),
          if (_result != null) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(
                  _resultOk
                      ? Icons.check_circle_rounded
                      : Icons.error_outline_rounded,
                  size: 18,
                  color: _resultOk ? scheme.primary : scheme.error,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _result!,
                    style: TextStyle(
                      color: _resultOk ? scheme.primary : scheme.error,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
