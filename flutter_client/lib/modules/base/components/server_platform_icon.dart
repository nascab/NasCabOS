import 'package:flutter/material.dart';

/// 服务器平台图标（Windows / macOS / Linux），矢量绘制，任意尺寸清晰。
///
/// 统一为「浅色圆角底板 + 品牌字形」：Windows 蓝色四宫格、macOS 苹果剪影、
/// Linux 企鹅（黑色身体 + 白色腹部 + 橙色喙与脚）。
class ServerPlatformIcon extends StatelessWidget {
  final String? platform;
  final double size;

  /// 字形主色覆盖（Windows 窗格 / 苹果 / 企鹅身体），默认使用品牌色
  final Color? color;

  const ServerPlatformIcon({
    super.key,
    required this.platform,
    this.size = 22,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final tileColor = isDark
        ? Colors.white.withValues(alpha: 0.94)
        : Colors.black.withValues(alpha: 0.06);

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: tileColor,
        borderRadius: BorderRadius.circular(size * 0.26),
      ),
      alignment: Alignment.center,
      child: SizedBox(
        width: size * 0.66,
        height: size * 0.66,
        child: CustomPaint(
          painter: _PlatformGlyphPainter(
            kind: _platformKindOf(platform),
            color: color,
          ),
        ),
      ),
    );
  }
}

enum _PlatformKind { windows, macos, linux }

_PlatformKind _platformKindOf(String? platform) {
  switch (platform?.toLowerCase().trim()) {
    case 'win32':
    case 'windows':
      return _PlatformKind.windows;
    case 'darwin':
    case 'macos':
    case 'mac':
      return _PlatformKind.macos;
    default:
      return _PlatformKind.linux;
  }
}

class _PlatformGlyphPainter extends CustomPainter {
  final _PlatformKind kind;
  final Color? color;

  const _PlatformGlyphPainter({required this.kind, this.color});

  /// 所有字形都在 24x24 的设计稿坐标内绘制
  static const double _designSize = 24;

  static const Color _windowsBlue = Color(0xFF0078D4);
  static const Color _ink = Color(0xFF1C1C1E);
  static const Color _tuxOrange = Color(0xFFFF9F0A);

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / _designSize;
    canvas.save();
    canvas.scale(scale, scale);

    Paint fillWith(Color c) => Paint()
      ..color = c
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    switch (kind) {
      case _PlatformKind.windows:
        canvas.drawPath(_windowsPath(), fillWith(color ?? _windowsBlue));
      case _PlatformKind.macos:
        canvas.drawPath(_applePath(), fillWith(color ?? _ink));
      case _PlatformKind.linux:
        // 身体（含白色腹部与眼白的镂空、黑色瞳孔）
        canvas.drawPath(_penguinBodyPath(), fillWith(color ?? _ink));
        // 喙与脚
        canvas.drawPath(_penguinAccentPath(), fillWith(_tuxOrange));
    }

    canvas.restore();
  }

  /// Windows：四宫格窗格
  Path _windowsPath() {
    const gap = 1.5;
    const pane = 8.25;
    const origin = 3.0;
    const radius = Radius.circular(1.2);

    final path = Path();
    for (final dx in [0.0, pane + gap]) {
      for (final dy in [0.0, pane + gap]) {
        path.addRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(origin + dx, origin + dy, pane, pane),
            radius,
          ),
        );
      }
    }
    return path;
  }

  /// macOS：苹果剪影（右侧咬口 + 顶部叶片）
  Path _applePath() {
    final body = Path()
      ..moveTo(12, 7.4)
      ..cubicTo(13.5, 5.8, 16.0, 5.3, 17.8, 6.5)
      ..cubicTo(20.3, 8.2, 21.0, 11.8, 19.9, 14.8)
      ..cubicTo(19.0, 17.4, 17.3, 20.8, 15.4, 20.8)
      ..cubicTo(14.3, 20.8, 13.5, 20.0, 12, 20.0)
      ..cubicTo(10.5, 20.0, 9.7, 20.8, 8.6, 20.8)
      ..cubicTo(6.7, 20.8, 5.0, 17.4, 4.1, 14.8)
      ..cubicTo(3.0, 11.8, 3.7, 8.2, 6.2, 6.5)
      ..cubicTo(8.0, 5.3, 10.5, 5.8, 12, 7.4)
      ..close();

    final bite = Path()
      ..addOval(
        Rect.fromCircle(center: const Offset(21.4, 11.6), radius: 3.1),
      );

    final leaf = Path()
      ..moveTo(12.2, 6.6)
      ..cubicTo(12.1, 4.3, 13.7, 2.6, 16.0, 2.3)
      ..cubicTo(16.1, 4.6, 14.5, 6.4, 12.2, 6.6)
      ..close();

    return Path.combine(PathOperation.difference, body, bite)
      ..addPath(leaf, Offset.zero);
  }

  /// Linux：企鹅身体（头 + 蛋形身体 + 翅膀），腹部与眼白镂空，眼内带瞳孔
  Path _penguinBodyPath() {
    final body = Path()
      // 头
      ..addOval(Rect.fromCircle(center: const Offset(12, 6.0), radius: 3.8))
      // 身体：上窄下宽的蛋形
      ..moveTo(12, 8.4)
      ..cubicTo(16.0, 8.4, 19.0, 12.0, 19.0, 16.4)
      ..cubicTo(19.0, 20.2, 16.0, 21.8, 12, 21.8)
      ..cubicTo(8.0, 21.8, 5.0, 20.2, 5.0, 16.4)
      ..cubicTo(5.0, 12.0, 8.0, 8.4, 12, 8.4)
      ..close()
      // 翅膀：沿身体两侧下垂
      ..addPath(
        _rotatedOval(
          center: const Offset(4.6, 15.0),
          rx: 1.4,
          ry: 4.8,
          angle: 0.28,
        ),
        Offset.zero,
      )
      ..addPath(
        _rotatedOval(
          center: const Offset(19.4, 15.0),
          rx: 1.4,
          ry: 4.8,
          angle: -0.28,
        ),
        Offset.zero,
      );

    final cutout = Path()
      // 腹部：贴合身体轮廓的蛋形
      ..moveTo(12, 11.4)
      ..cubicTo(14.4, 11.4, 15.8, 14.0, 15.8, 16.6)
      ..cubicTo(15.8, 19.4, 14.2, 20.6, 12, 20.6)
      ..cubicTo(9.8, 20.6, 8.2, 19.4, 8.2, 16.6)
      ..cubicTo(8.2, 14.0, 9.6, 11.4, 12, 11.4)
      ..close()
      // 眼白
      ..addOval(const Rect.fromLTRB(9.5, 4.4, 11.2, 7.4))
      ..addOval(const Rect.fromLTRB(12.8, 4.4, 14.5, 7.4));

    return Path.combine(PathOperation.difference, body, cutout)
      // 瞳孔
      ..addOval(Rect.fromCircle(center: const Offset(10.5, 6.0), radius: 0.6))
      ..addOval(Rect.fromCircle(center: const Offset(13.5, 6.0), radius: 0.6));
  }

  /// Linux：企鹅的喙与脚（橙色）
  Path _penguinAccentPath() {
    return Path()
      // 喙
      ..moveTo(10.9, 7.6)
      ..lineTo(13.1, 7.6)
      ..lineTo(12.0, 9.2)
      ..close()
      // 脚
      ..addOval(const Rect.fromLTRB(5.8, 20.4, 10.4, 22.8))
      ..addOval(const Rect.fromLTRB(13.6, 20.4, 18.2, 22.8));
  }

  Path _rotatedOval({
    required Offset center,
    required double rx,
    required double ry,
    required double angle,
  }) {
    final oval = Path()
      ..addOval(Rect.fromLTRB(-rx, -ry, rx, ry));
    final matrix = Matrix4.identity()
      ..translate(center.dx, center.dy)
      ..rotateZ(angle);
    return oval.transform(matrix.storage);
  }

  @override
  bool shouldRepaint(_PlatformGlyphPainter oldDelegate) =>
      oldDelegate.kind != kind || oldDelegate.color != color;
}
