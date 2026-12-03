import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../controllers/video_player_controller.dart';
import '../app_components/app_video_menus.dart';

/// 桌面端播放器右键菜单：仅保留常用选择项，均以二级菜单展开。
class PcVideoPlayerContextMenu {
  static void show(
    BuildContext context,
    Offset globalPosition,
    PlayerController controller,
  ) {
    final overlay = Overlay.of(context, rootOverlay: true);
    late OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _ContextMenuOverlay(
        hostContext: context,
        controller: controller,
        position: globalPosition,
        onDismiss: () {
          if (entry.mounted) entry.remove();
        },
      ),
    );
    overlay.insert(entry);
  }
}

class _ContextMenuOverlay extends StatefulWidget {
  const _ContextMenuOverlay({
    required this.hostContext,
    required this.controller,
    required this.position,
    required this.onDismiss,
  });

  final BuildContext hostContext;
  final PlayerController controller;
  final Offset position;
  final VoidCallback onDismiss;

  @override
  State<_ContextMenuOverlay> createState() => _ContextMenuOverlayState();
}

class _ContextMenuOverlayState extends State<_ContextMenuOverlay> {
  static const double _mainWidth = 200;
  static const double _rowHeight = 46;
  static const double _subWidth = 240;
  static const double _subMaxHeight = 340;
  static const List<IconData> _icons = [
    Icons.speed,
    Icons.high_quality,
    Icons.subtitles,
    Icons.audiotrack,
    Icons.loop,
    Icons.memory,
  ];

  int _active = -1;
  String? _hoveredLabel;
  late final List<Worker> _completionWorkers;
  bool _dismissing = false;

  @override
  void initState() {
    super.initState();
    _completionWorkers = [
      ever(widget.controller.position, (_) => _dismissIfCompleted()),
      ever(widget.controller.isPlaying, (_) => _dismissIfCompleted()),
    ];
    WidgetsBinding.instance.addPostFrameCallback((_) => _dismissIfCompleted());
  }

  @override
  void dispose() {
    for (final worker in _completionWorkers) {
      worker.dispose();
    }
    super.dispose();
  }

  /// 播放到片尾时自动收起菜单，与播放器的完播判定保持一致。
  void _dismissIfCompleted() {
    if (_dismissing || !mounted) return;
    final controller = widget.controller;
    final dur = controller.duration.value;
    if (dur <= Duration.zero) return;
    if (controller.position.value < dur - const Duration(seconds: 1)) return;
    if (controller.isPlaying.value) return;
    _dismissing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onDismiss();
    });
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final mainHeight = _rowHeight * _icons.length + 12;
    final top = widget.position.dy
        .clamp(8.0, math.max(8.0, size.height - mainHeight - 8))
        .toDouble();
    final left = widget.position.dx
        .clamp(8.0, math.max(8.0, size.width - _mainWidth - 8))
        .toDouble();

    double subLeft = left + _mainWidth + 4;
    if (subLeft + _subWidth > size.width - 8) {
      subLeft = left - _subWidth - 4;
    }
    if (subLeft < 8) subLeft = 8;
    final subTop = (top + _active * _rowHeight - 6)
        .clamp(8.0, math.max(8.0, size.height - _subMaxHeight - 8))
        .toDouble();

    return DefaultTextStyle(
      style: const TextStyle(
        color: Colors.white,
        fontSize: 14,
        decoration: TextDecoration.none,
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onDismiss,
              onSecondaryTap: widget.onDismiss,
            ),
          ),
          Positioned(
            left: left,
            top: top,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              child: _panel(
                width: _mainWidth,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < _icons.length; i++) _mainRow(i),
                  ],
                ),
              ),
            ),
          ),
          if (_active >= 0)
            Positioned(
              left: subLeft,
              top: subTop,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {},
                child: _panel(
                  width: _subWidth,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: _subMaxHeight),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: _submenuItems(),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _panel({required double width, required Widget child}) {
    return Container(
      width: width,
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E2C),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white12),
        boxShadow: const [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: child,
    );
  }

  Widget _mainRow(int index) {
    final labels = [
      'player_play_speed'.tr,
      'player_choose_quality'.tr,
      'player_choose_subtitle'.tr,
      'player_choose_audio'.tr,
      'player_loop'.tr,
      'player_decoder'.tr,
    ];
    final active = _active == index;
    return MouseRegion(
      onEnter: (_) => setState(() {
        _active = index;
        _hoveredLabel = null;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _active = index),
        child: Container(
          height: _rowHeight,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          color: active ? Colors.white10 : Colors.transparent,
          child: Row(
            children: [
              Icon(_icons[index], size: 20, color: Colors.white70),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  labels[index],
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    decoration: TextDecoration.none,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const Icon(Icons.chevron_right, size: 16, color: Colors.white38),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _submenuItems() {
    switch (_active) {
      case 0:
        return _speedItems();
      case 1:
        return _qualityItems();
      case 2:
        return _subtitleItems();
      case 3:
        return _audioItems();
      case 4:
        return _loopItems();
      case 5:
        return _decoderItems();
      default:
        return const [];
    }
  }

  List<Widget> _speedItems() {
    final selected = widget.controller.playbackSpeed.value;
    return [
      for (final speed in const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
        _subItem(
          label: '${speed}x',
          selected: selected == speed,
          onTap: () => widget.controller.setSpeed(speed),
        ),
    ];
  }

  List<Widget> _qualityItems() {
    final controller = widget.controller;
    final selected = controller.currentQuality.value;
    return [
      for (final q in controller.qualityOptions)
        _subItem(
          label: controller.qualityLabelShort(q),
          selected: selected == q,
          onTap: () => controller.changeQuality(q),
        ),
    ];
  }

  List<Widget> _subtitleItems() {
    final controller = widget.controller;
    final selected = controller.currentSubtitleTrack.value;
    return [
      _subItem(
        label: 'player_subtitle_search'.tr,
        icon: Icons.search,
        onTap: () =>
            AppVideoMenus.searchSubtitle(widget.hostContext, controller),
      ),
      _subItem(
        label: 'player_choose_server_subtitle'.tr,
        icon: Icons.cloud,
        onTap: () =>
            AppVideoMenus.pickServerSubtitle(widget.hostContext, controller),
      ),
      _subItem(
        label: 'player_upload_subtitle'.tr,
        icon: Icons.upload_file,
        onTap: () =>
            AppVideoMenus.uploadSubtitle(widget.hostContext, controller),
      ),
      Container(
        height: 1,
        margin: const EdgeInsets.symmetric(vertical: 4),
        color: Colors.white12,
      ),
      if (controller.subtitleTracks.isEmpty)
        _subItem(label: 'player_no_subtitle'.tr, selected: true)
      else
        for (final t in controller.subtitleTracks)
          _subItem(
            label: t,
            selected: selected == t,
            onTap: () => controller.setSubtitleTrack(t),
          ),
    ];
  }

  List<Widget> _audioItems() {
    final controller = widget.controller;
    final tracks = controller.audioTracks.isEmpty
        ? ['default'.tr]
        : controller.audioTracks;
    final selected = controller.currentAudioTrack.value;
    return [
      for (final t in tracks)
        _subItem(
          label: t,
          selected: selected == t,
          onTap: () => controller.setAudioTrack(t),
        ),
    ];
  }

  List<Widget> _loopItems() {
    final controller = widget.controller;
    final selected = controller.loopMode.value;
    final options = <String, String>{
      'sequence': 'player_loop_sequence'.tr,
      'single': 'player_loop_single'.tr,
      'all': 'player_loop_all'.tr,
      'shuffle': 'player_loop_shuffle'.tr,
    };
    return [
      for (final entry in options.entries)
        _subItem(
          label: entry.value,
          selected: selected == entry.key,
          onTap: () => controller.setLoopMode(entry.key),
        ),
    ];
  }

  List<Widget> _decoderItems() {
    final controller = widget.controller;
    final forceSoftware = controller.decoderForceSoftware.value;
    return [
      _subItem(
        label: 'player_decoder_hardware'.tr,
        selected: !forceSoftware,
        onTap: () => controller.setDecoderForceSoftware(false),
      ),
      _subItem(
        label: 'player_decoder_software'.tr,
        selected: forceSoftware,
        onTap: () => controller.setDecoderForceSoftware(true),
      ),
    ];
  }

  Widget _subItem({
    required String label,
    bool selected = false,
    VoidCallback? onTap,
    IconData? icon,
  }) {
    final hovered = onTap != null && _hoveredLabel == label;
    return MouseRegion(
      onEnter: (_) => setState(() => _hoveredLabel = label),
      onExit: (_) {
        if (_hoveredLabel == label) {
          setState(() => _hoveredLabel = null);
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap == null
            ? null
            : () {
                onTap();
                widget.onDismiss();
              },
        child: Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          color: hovered ? Colors.white10 : Colors.transparent,
          child: Row(
            children: [
              SizedBox(
                width: 20,
                child: icon != null
                    ? Icon(icon, size: 16, color: Colors.white70)
                    : selected
                    ? const Icon(
                        Icons.check,
                        size: 16,
                        color: Colors.blueAccent,
                      )
                    : null,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    color: onTap == null ? Colors.white38 : Colors.white,
                    fontSize: 13,
                    decoration: TextDecoration.none,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
