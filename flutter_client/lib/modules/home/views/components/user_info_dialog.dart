import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:get/get.dart';
import '../../../../core/api/api_controller.dart';
import '../../../../utils/app_window_title.dart';
import '../../../../core/user/current_user_controller.dart';
import '../../../../core/routes/app_routes.dart';
import '../../../../utils/toast_util.dart';
import '../../../../utils/clipboard_util.dart';
import '../../../base/components/server_platform_icon.dart';
import '../../../auth/beans/server_info_bean.dart';
import '../../../auth/service/server_storage_service.dart';
import '../../../music/play_service/controller/music_play_service_controller.dart';
import '../../../transfer/controllers/download_controller.dart';
import '../../../transfer/controllers/upload_controller.dart';
import '../../../transfer/models/transfer_task.dart';
import '../../../fileBackup/localBackup/local_backup_controller.dart';
import '../../../photoBackup/controller/photo_backup_controller.dart';

class UserInfoDialog extends StatefulWidget {
  const UserInfoDialog({super.key});

  @override
  State<UserInfoDialog> createState() => _UserInfoDialogState();
}

class _UserInfoDialogState extends State<UserInfoDialog> {
  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addPostFrameCallback((_) {
      AppWindowTitle.applyDefault();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final userCtrl = CurrentUserController.instance;
    final currentUser = userCtrl.current;

    // Find current server info
    final currentServerId = ApiController.instance.state.serverId;
    final currentBaseUrl = ApiController.instance.state.baseUrl;
    final currentUsername = (currentUser?.username ?? '').trim();
    final api = ApiController.instance;

    ServerInfoBean? currentServer;
    try {
      final servers = ServerStorageService.loadServers();
      // Try to find by serverId first
      if (currentServerId.isNotEmpty) {
        try {
          if (currentUsername.isNotEmpty) {
            currentServer = servers.firstWhere(
              (s) =>
                  s.serverId == currentServerId &&
                  (s.username ?? '').trim() == currentUsername,
            );
          } else {
            currentServer = servers.firstWhere(
              (s) => s.serverId == currentServerId,
            );
          }
        } catch (_) {}
      }

      // Fallback to url
      if (currentServer == null) {
        try {
          if (currentUsername.isNotEmpty) {
            currentServer = servers.firstWhere(
              (s) =>
                  s.serverUrl == currentBaseUrl &&
                  (s.username ?? '').trim() == currentUsername,
            );
          } else {
            currentServer = servers.firstWhere(
              (s) => s.serverUrl == currentBaseUrl,
            );
          }
        } catch (_) {}
      }
    } catch (e) {
      if (kDebugMode) {
        print('Error loading server info: $e');
      }
    }

    // Labels
    final serverNameLabel = 'server_name'.tr;
    final platformLabel = 'server_platform'.tr;
    final channelLabel = 'server_connect_channel'.tr;
    final serverIdLabel = 'server_id'.tr;
    final serverIpv4Value =
        kIsWeb ? '' : _resolveServerIpv4(currentServer, currentBaseUrl);
    final hasPairCode = (currentServer?.pairCode ?? '').trim().isNotEmpty;

    final sessionCh = (api.customHostname ?? '').trim();
    final storedCh = (currentServer?.customHostname ?? '').trim();
    final customDisp =
        sessionCh.isNotEmpty ? sessionCh : storedCh;
    final serverDisplayName = customDisp.isNotEmpty
        ? customDisp
        : ((currentServer?.serverName ?? '').trim().isNotEmpty
            ? currentServer!.serverName.trim()
            : (currentServer?.serverHostName ?? 'Unknown'));

    final isDark = theme.brightness == Brightness.dark;
    final username = currentUser?.username ?? 'Unknown';
    final phone = (currentUser?.phone ?? '').trim();

    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop && ApiController.instance.isAuthenticated) {
          AppWindowTitle.applyForSession(ApiController.instance.customHostname);
        }
      },
      child: Dialog(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 点击面板外的背景区域关闭弹层
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(context).maybePop(),
            ),
            Center(
              // 面板自身吸收点击，避免点击面板内部空白处触发关闭
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {},
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 340),
                  child: _buildPanel(
                    context,
                    isDark: isDark,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // 居中的头像 + 名称（Apple ID 弹层式布局）
                        Column(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(3),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: theme.colorScheme.primary.withValues(
                                  alpha: 0.14,
                                ),
                              ),
                              child: CircleAvatar(
                                radius: 30,
                                backgroundColor:
                                    theme.colorScheme.primaryContainer,
                                child: Text(
                                  (currentUser?.username ?? 'U')
                                      .substring(0, 1)
                                      .toUpperCase(),
                                  style: theme.textTheme.headlineSmall
                                      ?.copyWith(
                                        color: theme
                                            .colorScheme
                                            .onPrimaryContainer,
                                        fontWeight: FontWeight.w600,
                                      ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              username,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontSize: 17,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (phone.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Text(
                                  phone,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    fontSize: 13,
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                          ],
                        ),

                        const SizedBox(height: 20),

                        // 分组信息列表
                        _buildInfoGroup(
                          context,
                          isDark: isDark,
                          rows: [
                            _buildInfoRow(
                              context,
                              serverNameLabel,
                              serverDisplayName,
                            ),
                            _buildInfoRow(
                              context,
                              platformLabel,
                              currentServer?.getPlatformFriendlyName() ??
                                  'Unknown',
                              icon: ServerPlatformIcon(
                                platform: currentServer?.serverPlatform,
                                size: 18,
                              ),
                            ),
                            Obx(() {
                              // 传输类型在连接后 ~800ms 异步确认（还可能热升级 relay→direct），
                              // 监听 revision 避免对话框内定格打开时的值
                              final _ = api.connectChannelRevision.value;
                              return _buildInfoRow(
                                context,
                                channelLabel,
                                api.connectChannelDisplayValue,
                                trailing: (!kIsWeb || kDebugMode)
                                    ? TextButton(
                                        onPressed: () async {
                                          try {
                                            await _showDevConnectModePicker(
                                              context,
                                              hasPairCode: hasPairCode,
                                              currentServer: currentServer,
                                            );
                                          } catch (e) {
                                            ToastUtil.show(
                                              ApiController.formatP2pConnectError(
                                                e,
                                              ),
                                            );
                                          }
                                        },
                                        style: TextButton.styleFrom(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 4,
                                          ),
                                          minimumSize: Size.zero,
                                          tapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                          foregroundColor:
                                              theme.colorScheme.primary,
                                          backgroundColor: theme
                                              .colorScheme
                                              .primary
                                              .withValues(alpha: 0.12),
                                          textStyle: const TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                          ),
                                          shape: const StadiumBorder(),
                                        ),
                                        child: Text('dev_switch'.tr),
                                      )
                                    : null,
                                wrapTooltip: true,
                              );
                            }),
                            if (!kIsWeb)
                              _buildInfoRow(
                                context,
                                'IP',
                                serverIpv4Value.isEmpty
                                    ? 'Unknown'
                                    : serverIpv4Value,
                              ),
                            _buildInfoRow(
                              context,
                              serverIdLabel,
                              currentServerId,
                              copyable: true,
                            ),
                          ],
                        ),

                        const SizedBox(height: 20),

                        // 退出登录：Apple 破坏性操作样式（红字 + 淡红底）
                        SizedBox(
                          height: 44,
                          child: TextButton.icon(
                            onPressed: () {
                              _handleLogout();
                            },
                            icon: const Icon(Icons.logout_rounded, size: 18),
                            label: Text(
                              'home_status_logout'.tr,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            style: TextButton.styleFrom(
                              foregroundColor: isDark
                                  ? const Color(0xFFFF453A)
                                  : const Color(0xFFFF3B30),
                              backgroundColor:
                                  (isDark
                                          ? const Color(0xFFFF453A)
                                          : const Color(0xFFFF3B30))
                                      .withValues(alpha: 0.12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 苹果风格弹层面板：背景模糊 + 半透明底色 + 发丝描边 + 分层阴影
  Widget _buildPanel(
    BuildContext context, {
    required bool isDark,
    required Widget child,
  }) {
    const radius = 22.0;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.32 : 0.12),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.5 : 0.22),
            blurRadius: 48,
            offset: const Offset(0, 20),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 28, sigmaY: 28),
          child: Container(
            decoration: BoxDecoration(
              color: isDark
                  ? const Color(0xFF1C1C1E).withValues(alpha: 0.74)
                  : Colors.white.withValues(alpha: 0.8),
              borderRadius: BorderRadius.circular(radius),
              border: Border.all(
                width: 0.5,
                color: isDark
                    ? Colors.white.withValues(alpha: 0.14)
                    : Colors.black.withValues(alpha: 0.08),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
            child: child,
          ),
        ),
      ),
    );
  }

  /// 分组内嵌列表：行间用发丝分隔线
  Widget _buildInfoGroup(
    BuildContext context, {
    required bool isDark,
    required List<Widget> rows,
  }) {
    final fill = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : Colors.black.withValues(alpha: 0.035);
    final separator = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.06);

    return Container(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(width: 0.5, color: separator),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (int i = 0; i < rows.length; i++) ...[
            if (i > 0)
              Divider(
                height: 0.5,
                thickness: 0.5,
                indent: 14,
                endIndent: 14,
                color: separator,
              ),
            rows[i],
          ],
        ],
      ),
    );
  }

  Widget _buildInfoRow(
    BuildContext context,
    String label,
    String value, {
    Widget? icon,
    Widget? trailing,
    bool wrapTooltip = false,
    bool copyable = false,
  }) {
    return _InfoRow(
      label: label,
      value: value,
      icon: icon,
      trailing: trailing,
      wrapTooltip: wrapTooltip,
      copyable: copyable,
    );
  }

  Future<void> _showDevConnectModePicker(
    BuildContext context, {
    required bool hasPairCode,
    ServerInfoBean? currentServer,
  }) async {
    // ✓ 标识当前实际连接方式（与「连接方式」行展示一致）：
    // 直连勾选「直连」；P2P 时按实际传输类型勾选直连/中继，
    // kind 未确认（建连中）时按意图（强制中继模式）判定
    final api = ApiController.instance;
    final isP2p = api.isP2pMode;
    final kind = api.p2pTransportKind;
    final isRelay = isP2p &&
        (kind == P2pTransportKind.relay ||
            (kind == P2pTransportKind.unknown &&
                api.devConnectMode == DevConnectMode.p2pRelay));
    final selected = await showDialog<DevConnectMode>(
      context: context,
      builder: (context) {
        return SimpleDialog(
          backgroundColor: Theme.of(context).colorScheme.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Text('server_connect_channel'.tr),
          children: [
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(DevConnectMode.direct),
              child: Text(
                (!isP2p ? '✓ ' : '') + 'dev_connect_mode_direct'.tr,
              ),
            ),
            if (hasPairCode) ...[
              SimpleDialogOption(
                onPressed: () =>
                    Navigator.of(context).pop(DevConnectMode.p2pDirect),
                child: Text(
                  (isP2p && !isRelay ? '✓ ' : '') +
                      'dev_connect_mode_p2p_direct'.tr,
                ),
              ),
              SimpleDialogOption(
                onPressed: () =>
                    Navigator.of(context).pop(DevConnectMode.p2pRelay),
                child: Text(
                  (isRelay ? '✓ ' : '') +
                      'dev_connect_mode_p2p_relay'.tr,
                ),
              ),
            ],
          ],
        );
      },
    );
    if (selected == null) return;

    // 同步服务器级「远程连接偏好」：P2P中继→true、P2P直连→false（默认）。
    // 偏好随服务器条目持久化，此后所有建连（点击/自动重连/Failover）按此
    // 偏好解析，两处设置不再冲突
    if (hasPairCode && currentServer != null) {
      final newRelayPref = selected == DevConnectMode.p2pRelay;
      final affectsPref =
          selected == DevConnectMode.p2pRelay ||
          selected == DevConnectMode.p2pDirect;
      if (affectsPref && newRelayPref != currentServer.p2pRelayPreferred) {
        currentServer.p2pRelayPreferred = newRelayPref;
        try {
          final saved = ServerStorageService.loadServers();
          for (var i = 0; i < saved.length; i++) {
            if (ServerStorageService.isSameIdentity(saved[i], currentServer)) {
              saved[i].p2pRelayPreferred = newRelayPref;
              await ServerStorageService.saveServers(saved);
              break;
            }
          }
        } catch (_) {}
      }
    }

    await ApiController.instance.setDevConnectMode(selected);
    if (mounted) setState(() {});
  }

  /// 优先登录返回的 [ServerInfoBean.lanIpv4]，否则从当前 baseUrl / serverHost 取 IPv4。
  String _resolveServerIpv4(ServerInfoBean? server, String baseUrl) {
    final lan = (server?.lanIpv4 ?? '').trim();
    if (lan.isNotEmpty) return lan;
    final uri = Uri.tryParse(baseUrl.trim());
    final hostFromUrl = (uri?.host ?? '').trim();
    if (_isIpv4(hostFromUrl)) return hostFromUrl;
    final host = (server?.serverHost ?? '').trim();
    if (_isIpv4(host)) return host;
    return '';
  }

  bool _isIpv4(String host) {
    final s = host.trim();
    if (s.isEmpty) return false;
    if (!RegExp(r'^(\d{1,3}\.){3}\d{1,3}$').hasMatch(s)) return false;
    final parts = s.split('.');
    if (parts.length != 4) return false;
    for (final p in parts) {
      final v = int.tryParse(p);
      if (v == null || v < 0 || v > 255) return false;
    }
    return true;
  }

  void _handleLogout() {
    _handleLogoutAsync();
  }

  Future<void> _handleLogoutAsync() async {
    final uploadCtrl = Get.isRegistered<UploadController>()
        ? UploadController.instance
        : null;
    final downloadCtrl = Get.isRegistered<DownloadController>()
        ? Get.find<DownloadController>()
        : null;
    final photoBackupCtrl = Get.isRegistered<PhotoBackupController>()
        ? Get.find<PhotoBackupController>()
        : null;
    final localBackupCtrl = Get.isRegistered<LocalBackupController>()
        ? Get.find<LocalBackupController>()
        : null;

    final runningUploads = uploadCtrl == null
        ? const <TransferTask>[]
        : uploadCtrl.tasks
              .where(
                (t) =>
                    t.status == TransferStatus.pending ||
                    t.status == TransferStatus.uploading,
              )
              .toList();
    final runningDownloads = downloadCtrl == null
        ? const <TransferTask>[]
        : downloadCtrl.tasks
              .where((t) => t.status == TransferStatus.uploading)
              .toList();
    final photoBackupRunning = photoBackupCtrl != null &&
        photoBackupCtrl.tasks.any(
          (t) => photoBackupCtrl.runtimeOf(t.id).running.value,
        );
    final localBackupRunning = localBackupCtrl != null &&
        localBackupCtrl.profiles.any(
          (p) => localBackupCtrl.runtimeOf(p.id).busy.value,
        );

    if (runningUploads.isNotEmpty ||
        runningDownloads.isNotEmpty ||
        photoBackupRunning ||
        localBackupRunning) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('logout_transfer_running_title'.tr),
          content: Text('logout_transfer_running_content'.tr),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text('cancel'.tr),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text('confirm'.tr),
            ),
          ],
        ),
      );

      if (confirm != true) return;
    }

    if (uploadCtrl != null) {
      final active = uploadCtrl.tasks
          .where(
            (t) =>
                t.status == TransferStatus.pending ||
                t.status == TransferStatus.uploading,
          )
          .toList();
      for (final t in active) {
        try {
          uploadCtrl.deleteTask(t);
        } catch (_) {}
      }
    }

    if (downloadCtrl != null) {
      final running = downloadCtrl.tasks
          .where((t) => t.status == TransferStatus.uploading)
          .toList();
      for (final t in running) {
        try {
          await downloadCtrl.removeTask(t);
        } catch (_) {}
      }
    }

    photoBackupCtrl?.cancelAllRunning();
    localBackupCtrl?.stopAllRunningBackups();

    if (Get.isRegistered<MusicPlayServiceController>()) {
      final music = Get.find<MusicPlayServiceController>();
      unawaited(music.stop());
    }

    if (Get.isRegistered<LocalBackupController>()) {
      Get.find<LocalBackupController>().releaseRealtimeWatchers();
    }

    Get.find<CurrentUserController>().clear();
    ApiController.instance.clearAuthInfo();
    Get.back();

    if (kIsWeb) {
      AppRoutes.toLogin();
    } else {
      AppRoutes.toServerList();
    }
  }
}

/// 分组列表中的信息行：标签左对齐、值右对齐。
/// [copyable] 为 true 时整行可点击复制，悬浮时显示完整内容并出现复制图标。
class _InfoRow extends StatefulWidget {
  final String label;
  final String value;
  final Widget? icon;
  final Widget? trailing;
  final bool wrapTooltip;
  final bool copyable;

  const _InfoRow({
    required this.label,
    required this.value,
    this.icon,
    this.trailing,
    this.wrapTooltip = false,
    this.copyable = false,
  });

  @override
  State<_InfoRow> createState() => _InfoRowState();
}

class _InfoRowState extends State<_InfoRow> {
  bool _hovering = false;
  bool _copied = false;

  Future<void> _copy() async {
    if (widget.value.isEmpty) return;
    final ok = await ClipboardUtil.copyText(widget.value);
    ToastUtil.show(ok ? 'quick_share_copied'.tr : 'operation_failed'.tr);
    if (!ok || !mounted) return;
    setState(() => _copied = true);
    await Future.delayed(const Duration(milliseconds: 1500));
    if (mounted) setState(() => _copied = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final labelStyle = theme.textTheme.bodyMedium?.copyWith(
      fontSize: 13,
      color: theme.colorScheme.onSurfaceVariant,
    );
    final valueStyle = theme.textTheme.bodyMedium?.copyWith(
      fontSize: 13.5,
      fontWeight: FontWeight.w500,
      color: theme.colorScheme.onSurface,
    );

    // 可复制行在悬浮时展开完整内容，其余情况单行省略
    final expand = widget.copyable && _hovering;

    Widget valueText = Text(
      widget.value,
      style: valueStyle,
      maxLines: expand ? null : 1,
      overflow: expand ? TextOverflow.visible : TextOverflow.ellipsis,
      textAlign: TextAlign.right,
    );
    if (widget.wrapTooltip) {
      valueText = Tooltip(message: widget.value, child: valueText);
    }

    Widget row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        crossAxisAlignment: expand
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: [
          Text(widget.label, style: labelStyle),
          const SizedBox(width: 12),
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              crossAxisAlignment: expand
                  ? CrossAxisAlignment.start
                  : CrossAxisAlignment.center,
              children: [
                if (widget.icon != null) ...[
                  widget.icon!,
                  const SizedBox(width: 6),
                ],
                Flexible(child: valueText),
                if (widget.copyable && _hovering) ...[
                  const SizedBox(width: 6),
                  Icon(
                    _copied ? Icons.check_rounded : Icons.copy_rounded,
                    size: 14,
                    color: _copied
                        ? theme.colorScheme.primary
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ],
                if (widget.trailing != null) ...[
                  const SizedBox(width: 8),
                  widget.trailing!,
                ],
              ],
            ),
          ),
        ],
      ),
    );

    if (!widget.copyable) return row;

    return MouseRegion(
      cursor: SystemMouseCursors.copy,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _copy,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
          decoration: BoxDecoration(
            color: _hovering
                ? theme.colorScheme.primary.withValues(alpha: 0.08)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: row,
        ),
      ),
    );
  }
}
