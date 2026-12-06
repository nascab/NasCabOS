import 'package:flutter/material.dart';
import 'package:get/get.dart';
import '../auth_apple_widgets.dart';

/// 添加服务器列表项组件
class AddServerItemView extends StatelessWidget {
  final VoidCallback? onTap;
  final IconData icon;
  final String title;

  const AddServerItemView({
    super.key,
    this.onTap,
    this.icon = Icons.add,
    this.title = '',
  });

  static const double _radius = 14;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final titleText = title.isNotEmpty ? title : 'server_add'.tr;

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 2, 16, 6),
      child: Card(
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(_radius),
          side: BorderSide(
            width: 0.5,
            color: AuthAppleStyle.hairline(context),
          ),
        ),
        color: AuthAppleStyle.insetFill(context),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(_radius),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                // 图标：淡色圆角方块 + 主色图标
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(icon, size: 22, color: theme.colorScheme.primary),
                ),
                const SizedBox(width: 12),
                // 添加服务器文字
                Expanded(
                  child: Text(
                    titleText,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
