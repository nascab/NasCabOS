import 'clipboard_util_web.dart'
    if (dart.library.io) 'clipboard_util_io.dart'
    as platform;

/// 跨平台文本复制。
///
/// Web 端在 `navigator.clipboard` 不可用时（非安全上下文、旧浏览器、
/// iframe 权限受限等）会降级到 `document.execCommand('copy')`。
class ClipboardUtil {
  /// 复制 [text] 到剪贴板，返回是否成功。
  static Future<bool> copyText(String text) => platform.copyText(text);

  /// 读取剪贴板文本，不可用或失败时返回 null。
  static Future<String?> readText() => platform.readText();
}
