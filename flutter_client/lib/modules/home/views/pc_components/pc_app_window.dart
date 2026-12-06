import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:get/get.dart';
import '../pc_home_controller.dart';
import '../../../../core/theme/dark_theme.dart';
import '../../../base/components/custom_inset_border_shell.dart';

class PcWindowScope extends InheritedWidget {
  final String windowId;

  const PcWindowScope({
    super.key,
    required this.windowId,
    required super.child,
  });

  static PcWindowScope? of(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<PcWindowScope>();
  }

  @override
  bool updateShouldNotify(PcWindowScope oldWidget) =>
      windowId != oldWidget.windowId;
}

class PcAppWindow extends StatefulWidget {
  final String windowId;
  final WidgetBuilder viewBuilder;
  final String? title;
  final bool showTitle;
  const PcAppWindow({
    super.key,
    required this.windowId,
    required this.viewBuilder,
    this.title,
    this.showTitle = true,
  });

  static const double titleBarHeight = 40;
  static const double _topResizeStripHeight = 4;

  /// 窗口圆角（对齐 macOS 新版更大的窗口圆角）
  static const double _outerRadius = 20;

  /// 红绿灯距窗口左边缘的距离
  static const double _trafficLightInset = 18;

  @override
  State<PcAppWindow> createState() => _PcAppWindowState();
}

class _PcAppWindowState extends State<PcAppWindow> {
  /// 只创建一次，双击检测和内容可交互性探测复用
  final GlobalKey _contentKey = GlobalKey();

  /// 拖拽开始时清除内容层在命中测试缓存中的 entry
  final GlobalKey _passthroughKey = GlobalKey();

  void _onDragStateChanged(bool isDragging) {
    if (isDragging) {
      final ro =
          _passthroughKey.currentContext?.findRenderObject()
              as _RenderContentPassthrough?;
      // 将缓存的 HitTestResult 中内容 entry 替换为 no-op，
      // 后续 pointer move 复用缓存时不会再派发给内容层
      ro?.clearContentEntries();
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final isTerminal = widget.windowId == 'terminal';
    final isGallery = widget.windowId == 'image_view';
    final isMovie = widget.windowId == 'movie';
    if (isTerminal || isGallery) {
      return Theme(
        data: darkTheme,
        child: Builder(builder: (context) => _buildWindow(context)),
      );
    }
    return _buildWindow(context);
  }

  Widget _buildWindow(BuildContext context) {
    final ctrl = PcHomeController.instance;
    final theme = Theme.of(context);
    final isVideoPlayer = widget.windowId == 'video_player';
    final canResize = ctrl.windowCanResize(widget.windowId);
    const outerRadius = PcAppWindow._outerRadius;
    final themeBackgroundColor = isVideoPlayer
        ? Colors.black
        : theme.scaffoldBackgroundColor;
    final isDark = theme.brightness == Brightness.dark;
    final frameColor = isDark
        ? Colors.white.withValues(alpha: 0.14)
        : Colors.black.withValues(alpha: 0.14);
    final cornerIconColor = (isVideoPlayer
            ? Colors.white
            : theme.colorScheme.onSurface)
        .withValues(alpha: 0.5);

    final appContent = PcWindowScope(
      windowId: widget.windowId,
      child: widget.viewBuilder(context),
    );

    // 仅外框（阴影/描边）订阅焦点变化，内容层不受影响
    return Obx(() {
      final isFocused = ctrl.topmostApp == widget.windowId;
      return AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(outerRadius),
          boxShadow: _windowShadows(isDark: isDark, isFocused: isFocused),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(outerRadius),
          clipBehavior: Clip.antiAlias,
          child: CustomInsetBorderShell(
            radius: outerRadius,
            borderWidth: 0.5,
            borderColor: frameColor,
            backgroundColor: themeBackgroundColor,
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (_) => ctrl.focusWindow(widget.windowId),
              child: Stack(
                children: [
                  // 底层：拖拽区 — pointer down 时探测内容有无纯 tap 组件，有则跳过拖拽
                  Positioned(
                    left: 0,
                    top: 0,
                    right: 0,
                    height: PcAppWindow.titleBarHeight,
                    child: _DragArea(
                      windowId: widget.windowId,
                      checkInteractive: _hasInteractiveContentAt,
                      onDragStateChanged: _onDragStateChanged,
                    ),
                  ),
                  // 中层：内容（hitTest 永远返回 false，让 Stack 继续往下遍历）
                  Positioned.fill(
                    child: _ContentHitPassthrough(
                      key: _passthroughKey,
                      child: Builder(
                        key: _contentKey,
                        builder: (_) => appContent,
                      ),
                    ),
                  ),
                  // 顶层：红绿灯按钮
                  Positioned(
                    left: PcAppWindow._trafficLightInset,
                    top:
                        (PcAppWindow.titleBarHeight -
                            _TrafficLightButtonsState._dotSize) /
                        2,
                    child: _TrafficLightButtons(
                      windowId: widget.windowId,
                      canMinimize: ctrl.windowCanMinimize(widget.windowId),
                      canMaximize: ctrl.windowCanMaximize(widget.windowId),
                    ),
                  ),
                  if (canResize)
                    Positioned(
                      right: 1.6,
                      top: 1.6,
                      child: Tooltip(
                        message: '',
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: Image.asset(
                            'assets/icons/home/window_right_corner.png',
                            width: 16,
                            height: 16,
                            color: cornerIconColor,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    ),
                  if (canResize)
                    Positioned(
                      left: 1.6,
                      bottom: 1.6,
                      child: Tooltip(
                        message: '',
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: Image.asset(
                            'assets/icons/home/window_left_corner.png',
                            width: 16,
                            height: 16,
                            color: cornerIconColor,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    ),
                  if (canResize)
                    Positioned(
                      left: 0,
                      top: 0,
                      right: 0,
                      height: PcAppWindow._topResizeStripHeight,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.resizeUpDown,
                        child: const SizedBox.expand(),
                      ),
                    ),
                  // 最顶层：玻璃高光描边（不参与命中测试）
                  Positioned.fill(
                    child: IgnorePointer(
                      child: CustomPaint(
                        painter: _GlassStrokePainter(
                          radius: outerRadius,
                          topColor: Colors.white.withValues(
                            alpha: isDark
                                ? (isFocused ? 0.30 : 0.16)
                                : (isFocused ? 0.85 : 0.45),
                          ),
                          bottomColor: Colors.white.withValues(
                            alpha: isDark ? 0.04 : 0.10,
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
    });
  }

  /// 分层窗口阴影：聚焦时更深更立体，失焦时明显收弱（macOS 观感）
  List<BoxShadow> _windowShadows({
    required bool isDark,
    required bool isFocused,
  }) {
    final k = isFocused ? 1.0 : 0.45;
    if (isDark) {
      return [
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.32 * k),
          blurRadius: 1,
          offset: const Offset(0, 1),
        ),
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.42 * k),
          blurRadius: 24,
          offset: const Offset(0, 12),
        ),
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.34 * k),
          blurRadius: 64,
          offset: const Offset(0, 28),
        ),
        BoxShadow(
          color: Colors.white.withValues(alpha: 0.05 * k),
          blurRadius: 2,
          offset: const Offset(0, 1),
        ),
      ];
    }
    return [
      BoxShadow(
        color: Colors.black.withValues(alpha: 0.10 * k),
        blurRadius: 1,
        offset: const Offset(0, 1),
      ),
      BoxShadow(
        color: Colors.black.withValues(alpha: 0.16 * k),
        blurRadius: 20,
        offset: const Offset(0, 10),
      ),
      BoxShadow(
        color: Colors.black.withValues(alpha: 0.22 * k),
        blurRadius: 56,
        offset: const Offset(0, 26),
      ),
    ];
  }

  /// 探测内容层 [localPosition] 是否有交互组件（按钮等）。
  ///
  /// 匹配两类 [RenderPointerListener]：
  /// 1. 明确设置了 onPointerUp 的 Listener（原始逻辑，保留兼容）
  /// 2. 仅设置了 onPointerDown（GestureDetector 按钮），但限定其 RenderBox
  ///    尺寸必须较小（<=250），以排除大面积容器如 Scrollable/RawGestureDetector、
  ///    悬停包裹组件等。容器级的 RenderPointerListener 覆盖整个内容区域，
  ///    不应阻止标题栏的拖拽和双击行为。
  bool _hasInteractiveContentAt(Offset localPosition) {
    final box = _contentKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return false;

    final result = BoxHitTestResult();
    if (!box.hitTest(result, position: localPosition)) return false;

    return result.path.any((e) {
      if (e.target is! RenderPointerListener) return false;
      final l = e.target as RenderPointerListener;
      if (l.onPointerDown == null || l.onPointerMove != null) return false;

      // 明确设置了 onPointerUp → 肯定是有意处理 tap
      if (l.onPointerUp != null) return true;

      // 仅 onPointerDown（GestureDetector 常见模式）：检查尺寸，
      // 大面积容器（如 ScrollView 内部的 RawGestureDetector）跳过
      final rb = l as RenderBox;
      return rb.size.width <= 250 && rb.size.height <= 250;
    });
  }
}

/// 包裹内容层，hitTest 永远返回 false。
/// 这样 Stack 会继续遍历到底层的拖拽区，让内容可点击组件优先响应，
/// 未消费的事件自然落到拖拽区。
/// 同时记录内容 entry 在 HitTestResult 中的位置，
/// 拖拽开始时通过 [clearContentEntries] 从缓存结果中剔除，
/// 避免 pointer move 复用缓存时内容响应事件。
class _ContentHitPassthrough extends SingleChildRenderObjectWidget {
  const _ContentHitPassthrough({super.key, required super.child});

  @override
  _RenderContentPassthrough createRenderObject(BuildContext context) =>
      _RenderContentPassthrough();
}

class _RenderContentPassthrough extends RenderProxyBox {
  BoxHitTestResult? _lastResult;
  int _contentEntryStart = -1;
  int _contentEntryEnd = -1;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (child != null) {
      _contentEntryStart = result.path.length;
      child!.hitTest(result, position: position);
      _contentEntryEnd = result.path.length;
      _lastResult = result;
    }
    return false;
  }

  /// 将缓存的 HitTestResult 中内容层 entry 原地替换为 no-op，
  /// 不改变列表结构，避免 ConcurrentModificationError。
  /// Flutter pointer move 复用 pointer down 的命中测试结果，
  /// 拖拽开始时调用此方法，后续 move 事件将不再派发给内容。
  void clearContentEntries() {
    if (_lastResult != null && _contentEntryStart >= 0) {
      final path = _lastResult!.path as List<HitTestEntry>;
      for (
        int i = _contentEntryStart;
        i < _contentEntryEnd && i < path.length;
        i++
      ) {
        // 替换为自身，RenderObject 默认 handleEvent 是 no-op
        path[i] = BoxHitTestEntry(this, Offset.zero);
      }
      _contentEntryStart = -1;
      _contentEntryEnd = -1;
      _lastResult = null;
    }
  }
}

/// 标题栏拖拽区。Pointer down 时先通过 [checkInteractive] 探测内容层
/// 是否有纯 tap 组件，有则跳过拖拽（按钮即时响应）；
/// 没有才启动手动拖拽追踪。同时内置双击最大化检测。
class _DragArea extends StatefulWidget {
  final String windowId;
  final bool Function(Offset localPosition) checkInteractive;
  final ValueChanged<bool> onDragStateChanged;

  const _DragArea({
    required this.windowId,
    required this.checkInteractive,
    required this.onDragStateChanged,
  });

  @override
  State<_DragArea> createState() => _DragAreaState();
}

class _DragAreaState extends State<_DragArea> {
  bool _isDragging = false;
  Offset? _dragOrigin;

  // 双击检测
  DateTime? _lastTapTime;
  Offset? _lastTapPosition;
  static const _doubleTapWindow = Duration(milliseconds: 300);
  static const _doubleTapDistance = 20.0;

  void _handlePointerDown(PointerDownEvent event) {
    final ctrl = PcHomeController.instance;
    ctrl.focusWindow(widget.windowId);

    // 内容层该位置有纯 tap 按钮 → 不启动拖拽，让它优先响应
    if (widget.checkInteractive(event.localPosition)) return;

    // 双击检测
    final now = DateTime.now();
    if (_lastTapTime != null &&
        now.difference(_lastTapTime!) < _doubleTapWindow &&
        (_lastTapPosition! - event.localPosition).distance <
            _doubleTapDistance) {
      _lastTapTime = null;
      if (ctrl.windowCanMaximize(widget.windowId)) {
        ctrl.maximizeApp(widget.windowId);
      }
      return;
    }
    _lastTapTime = now;
    _lastTapPosition = event.localPosition;

    _isDragging = true;
    _dragOrigin = event.position;
    widget.onDragStateChanged(true);
  }

  void _stopDragging() {
    _isDragging = false;
    _dragOrigin = null;
    widget.onDragStateChanged(false);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = PcHomeController.instance;

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _handlePointerDown,
      onPointerMove: (event) {
        if (!_isDragging || _dragOrigin == null) return;
        if (ctrl.isMaximized(widget.windowId)) return;
        final delta = event.position - _dragOrigin!;
        final current =
            ctrl.windowPosition(widget.windowId) ??
            ctrl.getWindowPos(widget.windowId);
        ctrl.setLastPosition(widget.windowId, current + delta);
        _dragOrigin = event.position;
      },
      onPointerUp: (_) => _stopDragging(),
      onPointerCancel: (_) => _stopDragging(),
      child: const SizedBox.expand(),
    );
  }
}

/// 玻璃高光描边：顶部亮、底部弱的竖向渐变细线，模拟 macOS 窗口的边缘高光
class _GlassStrokePainter extends CustomPainter {
  final double radius;
  final Color topColor;
  final Color bottomColor;

  const _GlassStrokePainter({
    required this.radius,
    required this.topColor,
    required this.bottomColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    const strokeWidth = 1.0;
    final rect = (Offset.zero & size).deflate(strokeWidth / 2);
    if (rect.isEmpty) return;
    final rrect = RRect.fromRectAndRadius(
      rect,
      Radius.circular(radius - strokeWidth / 2),
    );
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [topColor, bottomColor],
      ).createShader(rect);
    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(_GlassStrokePainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.topColor != topColor ||
      oldDelegate.bottomColor != bottomColor;
}

enum _TrafficGlyph { close, minimize, zoom }

/// 红绿灯内的符号，用矢量绘制（关闭 ×、最小化 —、缩放双向三角）
class _TrafficGlyphPainter extends CustomPainter {
  final _TrafficGlyph glyph;

  const _TrafficGlyphPainter(this.glyph);

  static const _glyphColor = Color(0x8A000000);

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width * 0.21;

    switch (glyph) {
      case _TrafficGlyph.close:
        final stroke = Paint()
          ..color = _glyphColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.15
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(c + Offset(-r, -r), c + Offset(r, r), stroke);
        canvas.drawLine(c + Offset(-r, r), c + Offset(r, -r), stroke);
      case _TrafficGlyph.minimize:
        final stroke = Paint()
          ..color = _glyphColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.25
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(c + Offset(-r, 0), c + Offset(r, 0), stroke);
      case _TrafficGlyph.zoom:
        final fill = Paint()
          ..color = _glyphColor
          ..style = PaintingStyle.fill;
        final outer = size.width * 0.30;
        const gap = 0.6;
        final topRight = Path()
          ..moveTo(c.dx + outer, c.dy - outer)
          ..lineTo(c.dx + outer, c.dy - gap)
          ..lineTo(c.dx + gap, c.dy - outer)
          ..close();
        final bottomLeft = Path()
          ..moveTo(c.dx - outer, c.dy + outer)
          ..lineTo(c.dx - outer, c.dy + gap)
          ..lineTo(c.dx - gap, c.dy + outer)
          ..close();
        canvas.drawPath(topRight, fill);
        canvas.drawPath(bottomLeft, fill);
    }
  }

  @override
  bool shouldRepaint(_TrafficGlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph;
}

class _TrafficLightButtons extends StatefulWidget {
  final String windowId;
  final bool canMinimize;
  final bool canMaximize;

  const _TrafficLightButtons({
    required this.windowId,
    required this.canMinimize,
    required this.canMaximize,
  });

  @override
  State<_TrafficLightButtons> createState() => _TrafficLightButtonsState();
}

class _TrafficLightButtonsState extends State<_TrafficLightButtons> {
  bool _isHovering = false;
  int? _pressedIndex;

  static const double _dotSize = 12.0;
  static const double _spacing = 8.0;

  bool get _isFocused =>
      PcHomeController.instance.topmostApp == widget.windowId;

  Color _dotColor(int index) {
    if (!_isFocused) {
      return const Color(0xFF7A7A7A);
    }
    switch (index) {
      case 0:
        return const Color(0xFFFF5F57); // red - close
      case 1:
        return const Color(0xFFFFBD2E); // yellow - minimize
      case 2:
        return const Color(0xFF28C840); // green - maximize
      default:
        return Colors.grey;
    }
  }

  Widget _buildDot(int index, VoidCallback? onTap, _TrafficGlyph glyph) {
    final enabled = onTap != null;
    final baseColor = _dotColor(index);
    final dotColor = enabled ? baseColor : baseColor.withValues(alpha: 0.4);
    final isPressed = _pressedIndex == index;
    final showGlyph = _isHovering && _isFocused && enabled;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _pressedIndex = index),
      onTapUp: (_) => setState(() => _pressedIndex = null),
      onTapCancel: () => setState(() => _pressedIndex = null),
      onTap: () {
        PcHomeController.instance.focusWindow(widget.windowId);
        onTap?.call();
      },
      child: AnimatedScale(
        scale: isPressed ? 0.88 : 1.0,
        duration: const Duration(milliseconds: 90),
        curve: Curves.easeOut,
        child: Container(
          width: _dotSize,
          height: _dotSize,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color.lerp(dotColor, Colors.white, isPressed ? 0.0 : 0.2)!,
                Color.lerp(dotColor, Colors.black, isPressed ? 0.12 : 0.0)!,
              ],
            ),
            border: Border.all(
              width: 0.5,
              color: Colors.black.withValues(alpha: 0.14),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.12),
                blurRadius: 1,
                offset: const Offset(0, 0.5),
              ),
            ],
          ),
          child: showGlyph ? CustomPaint(painter: _TrafficGlyphPainter(glyph)) : null,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = PcHomeController.instance;

    return Obx(
      () => MouseRegion(
        onEnter: (_) => setState(() => _isHovering = true),
        onExit: (_) => setState(() {
          _isHovering = false;
          _pressedIndex = null;
        }),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildDot(0, () => ctrl.closeApp(widget.windowId), _TrafficGlyph.close),
            SizedBox(width: _spacing),
            _buildDot(
              1,
              widget.canMinimize ? () => ctrl.minimizeApp(widget.windowId) : null,
              _TrafficGlyph.minimize,
            ),
            SizedBox(width: _spacing),
            _buildDot(
              2,
              widget.canMaximize ? () => ctrl.maximizeApp(widget.windowId) : null,
              _TrafficGlyph.zoom,
            ),
          ],
        ),
      ),
    );
  }
}

