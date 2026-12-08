import 'dart:math' as math;

import 'package:elegant_notification/elegant_notification.dart';
import 'package:elegant_notification/resources/arrays.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:get/get.dart';

import 'device_utils.dart';

/// 轻量提示工具（基于 elegant_notification）。
///
/// - PC 端：停靠在屏幕右上角的局部区域
/// - 手机端：状态栏下方居中的悬浮卡片
/// - 提示只占自身区域，不拦截其他组件点击
class ToastUtil {
  static const Duration _duration = Duration(milliseconds: 2600);
  static const Duration _animationDuration = Duration(milliseconds: 320);
  static const int _maxLines = 3;
  static const double _pcWidth = 340;
  static const double _mobileMaxWidth = 420;
  static const double _progressBarHeight = 3;

  /// 图标 + 竖分隔线 + 间距 + 关闭按钮占用的横向宽度
  static const double _contentHorizontalInset = 81;

  static ElegantNotification? _current;
  static bool _pending = false;

  static void show(String message, {String title = ''}) {
    if (message.trim().isEmpty) return;
    if (SchedulerBinding.instance.schedulerPhase != SchedulerPhase.idle) {
      if (_pending) return;
      _pending = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _pending = false;
        _show(message, title);
      });
      return;
    }
    _show(message, title);
  }

  static void _show(String message, String title) {
    final overlay = Get.key.currentState?.overlay;
    if (overlay == null) return;
    final context = overlay.context;
    final media = MediaQuery.of(context);
    final theme = Theme.of(context);
    final isPc = DeviceUtils.isDesktop;
    final resolvedTitle = title.isNotEmpty ? title.tr : '';

    // 同一时间只保留一条，避免重叠
    _current?.closeOverlay();
    _current = null;

    final width = isPc
        ? _pcWidth
        : math.min(_mobileMaxWidth, media.size.width - 32);
    final descriptionStyle =
        theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurface,
          fontSize: 14,
          height: 1.35,
        ) ??
        const TextStyle(fontSize: 14, height: 1.35);
    final titleStyle = descriptionStyle.copyWith(
      fontWeight: FontWeight.w600,
    );

    // 提示卡片高度固定，需按文本实测高度计算，避免内容溢出
    final textWidth = math.max(80.0, width - _contentHorizontalInset);
    final titleHeight = resolvedTitle.isEmpty
        ? 0.0
        : _measure(resolvedTitle, titleStyle, textWidth, context, 1) + 5;
    final descriptionHeight = _measure(
      message,
      descriptionStyle,
      textWidth,
      context,
      _maxLines,
    );
    final height =
        math.max(40.0, titleHeight + descriptionHeight) + 24 + _progressBarHeight;

    final notification = ElegantNotification.info(
      title: resolvedTitle.isEmpty
          ? null
          : Text(
              resolvedTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: titleStyle,
            ),
      description: Text(
        message,
        maxLines: _maxLines,
        overflow: TextOverflow.ellipsis,
        style: descriptionStyle,
      ),
      width: width,
      height: height,
      background: theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(12),
      verticalDividerColor: theme.dividerColor,
      toastDuration: _duration,
      animationDuration: _animationDuration,
      animationCurve: Curves.easeOutCubic,
      position: isPc ? Alignment.topRight : Alignment.topCenter,
      animation: isPc ? AnimationType.fromRight : AnimationType.fromTop,
      // PC 端需避开顶部 36px 状态栏
      notificationMargin: isPc ? 48 : 16,
      progressBarHeight: _progressBarHeight,
      shadow: BoxShadow(
        color: Colors.black.withValues(alpha: 0.18),
        blurRadius: 16,
        offset: const Offset(0, 6),
      ),
    );
    notification.show(context);
    _current = notification;
  }

  static double _measure(
    String text,
    TextStyle style,
    double maxWidth,
    BuildContext context,
    int maxLines,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: maxLines,
      ellipsis: '…',
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: maxWidth);
    return painter.height;
  }
}
