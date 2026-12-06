import 'package:NasCabOS/utils/device_utils.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../../../modules/base/components.dart';
import './server_add_controller.dart';
import '../../../../core/theme/dark_theme.dart';
import '../../../../utils/dimens_util.dart';
import '../auth_apple_widgets.dart';

/// 添加服务器界面 - 使用 GetX 重构
class ServerAddView extends GetView<ServerAddController> {
  const ServerAddView({super.key});

  @override
  Widget build(BuildContext context) {
    // 获取路由参数
    return GetBuilder<ServerAddController>(
      init: ServerAddController(),
      builder: (controller) {
        return _buildContent(context);
      },
    );
  }

  Widget _buildContent(BuildContext context) {
    return Theme(
      data: darkTheme,
      child: Builder(
        builder: (context) {
          final theme = Theme.of(context);
          final isMobile = DeviceUtils.isPhone(context);

          return Center(
            child: Container(
              height: isMobile ? double.infinity : null,
              constraints: BoxConstraints(
                maxWidth: isMobile ? double.infinity : 500,
                maxHeight: isMobile ? double.infinity : 800,
              ),
              margin: isMobile
                  ? EdgeInsets.zero
                  : const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
              child: AuthGlassCard(
                radius: DimensUtil.authCenterCardRadius(context),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CustomAuthHeader(
                        title: 'server_add'.tr,
                        onBack: () => controller.goBack(),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(20),
                        child: Form(
                          key: controller.formKey,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              AuthAppleTextField(
                                controller: controller.serverNameController,
                                labelText: 'server_add_name_label'.tr,
                                validator: (value) {
                                  if (value == null || value.isEmpty) {
                                    return 'server_add_name_required'.tr;
                                  }
                                  return null;
                                },
                              ),
                              const SizedBox(height: 16),
                              if (controller.isP2pMode) ...[
                                AuthAppleTextField(
                                  controller: controller.pairCodeController,
                                  labelText: 'server_pair_code_label'.tr,
                                  readOnly: true,
                                  enabled: false,
                                ),
                                const SizedBox(height: 16),
                              ] else ...[
                                Row(
                                  children: [
                                    Text(
                                      'server_add_protocol'.tr,
                                      style: TextStyle(
                                        fontSize: 14,
                                        color: theme.colorScheme.onSurface
                                            .withValues(alpha: 0.7),
                                      ),
                                    ),
                                    const SizedBox(width: 16),
                                    Obx(
                                      () => SegmentedButton<String>(
                                        segments: const [
                                          ButtonSegment(
                                            value: 'http',
                                            label: Text('HTTP'),
                                          ),
                                          ButtonSegment(
                                            value: 'https',
                                            label: Text('HTTPS'),
                                          ),
                                        ],
                                        selected: {controller.protocol.value},
                                        showSelectedIcon: false,
                                        onSelectionChanged: (values) =>
                                            controller.toggleProtocol(
                                              values.first,
                                            ),
                                        style: SegmentedButton.styleFrom(
                                          backgroundColor: AuthAppleStyle
                                              .insetFill(context),
                                          foregroundColor:
                                              theme.colorScheme.onSurface,
                                          selectedBackgroundColor:
                                              theme.colorScheme.primary,
                                          selectedForegroundColor: Colors.white,
                                          side: BorderSide(
                                            width: 0.5,
                                            color: AuthAppleStyle.hairline(
                                              context,
                                            ),
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 16,
                                            vertical: 8,
                                          ),
                                          textStyle: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                          shape: RoundedRectangleBorder(
                                            borderRadius: BorderRadius.circular(
                                              10,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 16),
                                Obx(
                                  () => AuthAppleTextField(
                                    controller: controller.serverUrlController,
                                    labelText: 'server_add_address_label'.tr,
                                    hintText: 'server_add_address_hint'.tr,
                                    prefixText:
                                        '${controller.protocol.value}://',
                                    validator: (value) {
                                      if (value == null || value.isEmpty) {
                                        return 'server_add_address_required'.tr;
                                      }
                                      final pattern = r'^[a-zA-Z0-9.-]+(:\d+)?$';
                                      if (!RegExp(pattern).hasMatch(value)) {
                                        return 'server_add_address_invalid'.tr;
                                      }
                                      return null;
                                    },
                                  ),
                                ),
                                const SizedBox(height: 16),
                              ],
                              AuthAppleTextField(
                                controller: controller.usernameController,
                                labelText: 'username'.tr,
                                validator: (value) {
                                  if (value == null || value.isEmpty) {
                                    return 'server_add_username_required'.tr;
                                  }
                                  return null;
                                },
                              ),
                              const SizedBox(height: 16),
                              AuthAppleTextField(
                                controller: controller.passwordController,
                                labelText: 'password'.tr,
                                obscureText: true,
                                validator: (value) {
                                  if (value == null || value.isEmpty) {
                                    return 'server_add_password_required'.tr;
                                  }
                                  return null;
                                },
                              ),
                              const SizedBox(height: 8),
                              Obx(
                                () => CheckboxListTile(
                                  value: controller
                                      .needInputPwdEveryTime
                                      .value,
                                  onChanged: (value) =>
                                      controller.toggleNeedInputPwdEveryTime(
                                        value ?? false,
                                      ),
                                  controlAffinity:
                                      ListTileControlAffinity.leading,
                                  contentPadding: EdgeInsets.zero,
                                  dense: true,
                                  title: Text(
                                    'server_need_input_password_every_time'.tr,
                                    style: const TextStyle(fontSize: 14),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 32),
                              Obx(
                                () => AuthAppleButton(
                                  text: 'server_add_button'.tr,
                                  onPressed: controller.isLoading.value
                                      ? null
                                      : () => controller.handleSubmit(),
                                  isDisabled: controller.isLoading.value,
                                  icon: controller.isLoading.value
                                      ? const SizedBox(
                                          width: 20,
                                          height: 20,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                  Colors.white,
                                                ),
                                          ),
                                        )
                                      : null,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
