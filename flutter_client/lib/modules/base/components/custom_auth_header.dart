import 'package:NasCabOS/utils/device_utils.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'custom_divider.dart';

/// 认证模块通用的头部组件
class CustomAuthHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  final IconData? icon;
  final VoidCallback? onBack;
  final List<Widget>? actions;
  final bool showDivider;

  /// 标题行下方、分割线上方的附加内容（如设置项行）
  final Widget? bottom;

  const CustomAuthHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.onBack,
    this.actions,
    this.showDivider = true,
    this.bottom,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isMobile = DeviceUtils.isPhone(context);
    final isDark = theme.brightness == Brightness.dark;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          // 存在 bottom 时收紧标题行底部间距，由 bottom 自身控制节奏
          padding: EdgeInsets.fromLTRB(
            20,
            20 + (isMobile ? context.mediaQueryPadding.top : 0),
            20,
            bottom != null ? 4 : 18,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // 返回按钮：圆形淡色底 + 雪佛龙图标
              if (onBack != null) ...[
                Material(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.08)
                      : Colors.black.withValues(alpha: 0.05),
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onBack,
                    child: SizedBox(
                      width: 32,
                      height: 32,
                      child: Icon(
                        Icons.chevron_left_rounded,
                        color: theme.colorScheme.onSurface,
                        size: 22,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
              ],
              // 图标
              if (icon != null) ...[
                Icon(
                  icon,
                  color: theme.colorScheme.primary,
                  size: 22,
                ),
                const SizedBox(width: 10),
              ],
              // 标题
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w600,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                    if ((subtitle ?? '').trim().isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        subtitle!.trim(),
                        style: TextStyle(
                          fontSize: 13,
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.6,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              // 右侧操作按钮
              if (actions != null) ...actions!,
            ],
          ),
        ),
        // 标题行下方的附加内容（位于分割线之上）
        if (bottom != null) bottom!,
        // 分割线：发丝线
        if (showDivider)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: CustomDivider(
              color: isDark
                  ? Colors.white.withValues(alpha: 0.12)
                  : Colors.black.withValues(alpha: 0.08),
              height: 0.5,
              thickness: 0.5,
            ),
          ),
      ],
    );
  }
}
