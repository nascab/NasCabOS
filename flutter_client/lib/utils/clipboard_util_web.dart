import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

/// Web 端复制：优先 Clipboard API，不可用时降级为 `execCommand`。
Future<bool> copyText(String text) async {
  if (_hasClipboardApi()) {
    try {
      await web.window.navigator.clipboard.writeText(text).toDart;
      return true;
    } catch (_) {
      // 页面失焦、iframe 权限受限等场景继续走 execCommand 兜底。
    }
  }
  return _legacyCopy(text);
}

/// 读取剪贴板文本；Clipboard API 不可用时返回 null。
Future<String?> readText() async {
  if (_hasClipboardApi()) {
    try {
      final value = await web.window.navigator.clipboard.readText().toDart;
      return value.toDart;
    } catch (_) {
      return null;
    }
  }
  return null;
}

/// `navigator.clipboard` 仅在安全上下文（HTTPS / localhost）且浏览器支持时存在。
bool _hasClipboardApi() {
  try {
    return web.window.navigator.has('clipboard');
  } catch (_) {
    return false;
  }
}

/// 兼容非安全上下文与旧浏览器；必须在用户点击的同步调用栈内执行。
bool _legacyCopy(String text) {
  final body = web.document.body;
  if (body == null) return false;
  final textArea = web.HTMLTextAreaElement()
    ..value = text
    ..setAttribute('readonly', '')
    ..style.setProperty('position', 'fixed')
    ..style.setProperty('top', '-9999px')
    ..style.setProperty('left', '-9999px')
    ..style.setProperty('opacity', '0');
  body.appendChild(textArea);
  try {
    textArea.focus();
    textArea.select();
    return web.document.execCommand('copy');
  } catch (_) {
    return false;
  } finally {
    body.removeChild(textArea);
  }
}
