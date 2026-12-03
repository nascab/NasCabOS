import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../controllers/video_player_controller.dart';

/// 原画解码器选择：硬解优先 / 强制软解（FFmpeg）。
/// 选择结果仅保留在本次 PlayerController 会话内，关闭播放器后恢复默认策略。
Future<void> showDecoderSettingsDialog(PlayerController controller) {
  return Get.dialog<void>(
    Dialog(
      backgroundColor: const Color(0xFF1E1E2C),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Obx(() {
            final forceSoftware = controller.decoderForceSoftware.value;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.memory, color: Colors.white, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'player_decoder'.tr,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white),
                      onPressed: () => Get.back(),
                    ),
                  ],
                ),
                Text(
                  'player_decoder_desc'.tr,
                  style: const TextStyle(color: Colors.white60, fontSize: 12),
                ),
                const SizedBox(height: 16),
                _DecoderOptionTile(
                  selected: !forceSoftware,
                  title: 'player_decoder_hardware'.tr,
                  subtitle: 'player_decoder_hardware_desc'.tr,
                  onTap: () async {
                    Get.back();
                    await controller.setDecoderForceSoftware(false);
                  },
                ),
                const SizedBox(height: 10),
                _DecoderOptionTile(
                  selected: forceSoftware,
                  title: 'player_decoder_software'.tr,
                  subtitle: 'player_decoder_software_desc'.tr,
                  onTap: () async {
                    Get.back();
                    await controller.setDecoderForceSoftware(true);
                  },
                ),
              ],
            );
          }),
        ),
      ),
    ),
  );
}

class _DecoderOptionTile extends StatelessWidget {
  const _DecoderOptionTile({
    required this.selected,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final bool selected;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.06),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? Colors.blueAccent : Colors.white24,
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              color: selected ? Colors.blueAccent : Colors.white54,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: selected ? Colors.blueAccent : Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      color: Colors.white60,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
