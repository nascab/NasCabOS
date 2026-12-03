import 'package:flutter/services.dart';

/// 非 Web 平台使用 Flutter 原生剪贴板。
Future<bool> copyText(String text) async {
  try {
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  } catch (_) {
    return false;
  }
}

/// 非 Web 平台使用 Flutter 原生剪贴板读取文本。
Future<String?> readText() async {
  try {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text;
  } catch (_) {
    return null;
  }
}
