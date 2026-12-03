/**
 * SQLite GLOB 路径前缀工具。
 * GLOB 大小写敏感，前缀模式可走索引范围扫描（path>? AND path<?）；
 * LIKE 前缀在默认 case_sensitive_like=OFF 时无法利用索引，且 _/% 会误通配。
 */

// 转义 GLOB 特殊字符，保证含 [ ] * ? 的目录名（如字幕组名）按字面匹配
function escapeGlobLiteral(input) {
  return String(input === undefined || input === null ? '' : input).replace(/[*?[\]]/g, ch => `[${ch}]`);
}

// 构造目录前缀 GLOB 模式：匹配 prefix 下的任意层级路径
function pathPrefixGlob(prefix) {
  return `${escapeGlobLiteral(prefix)}*`;
}

module.exports = { escapeGlobLiteral, pathPrefixGlob };
