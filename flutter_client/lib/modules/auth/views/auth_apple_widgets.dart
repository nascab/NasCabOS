import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../base/components/custom_button.dart';
import '../../base/components/custom_text_field.dart';

/// 认证模块（登录 / 添加服务器 / 服务器列表）的苹果风格基础样式。
///
/// 仅供 auth 页面使用，避免改动全局共享组件的默认样式。
class AuthAppleStyle {
  AuthAppleStyle._();

  /// 卡片圆角（桌面端），移动端整屏铺满时传 0
  static const double cardRadius = 22;

  /// 主按钮：纯色填充、无阴影、圆角 12
  static ButtonStyle primaryButton(BuildContext context) {
    final theme = Theme.of(context);
    return ElevatedButton.styleFrom(
      backgroundColor: theme.colorScheme.primary,
      foregroundColor: Colors.white,
      disabledBackgroundColor: theme.colorScheme.primary.withValues(
        alpha: 0.4,
      ),
      disabledForegroundColor: Colors.white.withValues(alpha: 0.7),
      elevation: 0,
      shadowColor: Colors.transparent,
      minimumSize: const Size(80, 46),
      padding: const EdgeInsets.symmetric(horizontal: 20),
      textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    );
  }

  /// 胶囊形次要按钮（用于输入框后缀、行内操作）
  static ButtonStyle capsuleButton(
    BuildContext context, {
    bool filled = true,
  }) {
    final theme = Theme.of(context);
    return TextButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      minimumSize: Size.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      foregroundColor: theme.colorScheme.primary,
      backgroundColor: filled
          ? theme.colorScheme.primary.withValues(alpha: 0.16)
          : Colors.transparent,
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      shape: const StadiumBorder(),
    );
  }

  /// 内嵌卡片（列表项）填充色与发丝描边
  static Color insetFill(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return isDark
        ? Colors.white.withValues(alpha: 0.06)
        : Colors.black.withValues(alpha: 0.04);
  }

  static Color hairline(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.08);
  }
}

/// 苹果风格玻璃卡片：背景模糊 + 半透明底色 + 发丝描边 + 分层阴影
class AuthGlassCard extends StatelessWidget {
  final Widget child;
  final double radius;

  const AuthGlassCard({
    super.key,
    required this.child,
    this.radius = AuthAppleStyle.cardRadius,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        boxShadow: radius <= 0
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.3 : 0.1),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.45 : 0.2),
                  blurRadius: 48,
                  offset: const Offset(0, 20),
                ),
              ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 30, sigmaY: 30),
          child: Container(
            decoration: BoxDecoration(
              color: isDark
                  ? const Color(0xFF1C1C1E).withValues(alpha: 0.62)
                  : Colors.white.withValues(alpha: 0.74),
              borderRadius: BorderRadius.circular(radius),
              border: Border.all(
                width: 0.5,
                color: isDark
                    ? Colors.white.withValues(alpha: 0.16)
                    : Colors.black.withValues(alpha: 0.08),
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// 苹果风格输入框：圆角 12、半透明填充、发丝描边、聚焦时主色描边
class AuthAppleTextField extends StatelessWidget {
  final TextEditingController? controller;
  final String? labelText;
  final String? hintText;
  final String? prefixText;
  final Widget? suffixIcon;
  final bool obscureText;
  final bool readOnly;
  final bool enabled;
  final FormFieldValidator<String>? validator;
  final Iterable<String>? autofillHints;

  const AuthAppleTextField({
    super.key,
    this.controller,
    this.labelText,
    this.hintText,
    this.prefixText,
    this.suffixIcon,
    this.obscureText = false,
    this.readOnly = false,
    this.enabled = true,
    this.validator,
    this.autofillHints,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    OutlineInputBorder border(Color color, double width) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide(color: color, width: width),
    );

    final hairline = AuthAppleStyle.hairline(context);

    return CustomTextField(
      controller: controller,
      labelText: labelText,
      hintText: hintText,
      prefixText: prefixText,
      suffixIcon: suffixIcon,
      obscureText: obscureText,
      readOnly: readOnly,
      enabled: enabled,
      validator: validator,
      autofillHints: autofillHints,
      filled: true,
      fillColor: AuthAppleStyle.insetFill(context),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      hintStyle: TextStyle(
        fontSize: 14,
        color: theme.colorScheme.onSurface.withValues(alpha: 0.45),
      ),
      border: border(hairline, 0.5),
      enabledBorder: border(hairline, 0.5),
      focusedBorder: border(theme.colorScheme.primary, 1.5),
      errorBorder: border(theme.colorScheme.error, 1),
      disabledBorder: border(hairline, 0.5),
    );
  }
}

/// 苹果风格主按钮（基于共享的 [CustomButton]，仅覆盖样式）
class AuthAppleButton extends StatelessWidget {
  final String text;
  final VoidCallback? onPressed;
  final bool isDisabled;
  final Widget? icon;
  final double? width;
  final double? height;

  const AuthAppleButton({
    super.key,
    required this.text,
    required this.onPressed,
    this.isDisabled = false,
    this.icon,
    this.width,
    this.height,
  });

  @override
  Widget build(BuildContext context) {
    return CustomButton(
      text: text,
      onPressed: onPressed,
      isDisabled: isDisabled,
      icon: icon,
      width: width,
      height: height,
      style: AuthAppleStyle.primaryButton(context),
    );
  }
}
