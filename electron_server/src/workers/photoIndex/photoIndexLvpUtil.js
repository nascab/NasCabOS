'use strict';

const path = require('path');
const lvpUtil = require('../../utils/lvpUtil');

const PHOTO_EXTS = ['.jpg', '.jpeg', '.heic', '.heif'];
const VIDEO_EXTS = ['.mp4', '.mov'];

// 静图与 Live 视频拍摄时间允许的最大偏差。
const TIME_TOLERANCE_MS = 10_000;
// Live 视频时长上限（秒），超过则不视为 Live Photo 视频（Apple Live Photo 通常 1~5s）。
const LVP_VIDEO_MAX_DURATION_SEC = 10;

function makeCandidateNames(baseName, exts) {
  const res = [];
  for (const ext of exts) {
    res.push(`${baseName}${ext.toLowerCase()}`);
    res.push(`${baseName}${ext.toUpperCase()}`);
  }
  return Array.from(new Set(res));
}

/**
 * 判断视频索引是否带有 Apple Live Photo 内容标识符。
 * Live Photo 的 MOV 会带 com.apple.quicktime.content.identifier。
 */
function hasLvpId(row) {
  return !!(row && row.lvp_id && String(row.lvp_id).trim());
}

function pickBestByTime(rows, targetMs, toleranceMs = TIME_TOLERANCE_MS) {
  let best = null;
  let bestDiff = Number.POSITIVE_INFINITY;
  for (const r of rows) {
    const t = new Date(r.original_time || 0).getTime();
    if (!Number.isFinite(t) || t <= 0) continue;
    const diff = Math.abs(t - targetMs);
    if (diff <= toleranceMs && diff < bestDiff) {
      best = r;
      bestDiff = diff;
    }
  }
  return best;
}

/**
 * 从候选行中挑选配对目标：优先时间最接近的；时间缺失时仅当候选唯一才配对，避免误配。
 */
function pickPairedRow(rows, targetMs) {
  if (!rows || rows.length === 0) return null;
  const best = pickBestByTime(rows, targetMs);
  if (best) return best;
  return rows.length === 1 ? rows[0] : null;
}

function applyMergeLvpFlags(base, exifData) {
  if (!base || !exifData) return;
  if (lvpUtil && typeof lvpUtil.isMergeLvp === 'function' && lvpUtil.isMergeLvp(exifData)) {
    base.is_lvp = 1;
    base.is_merge_lvp = 1;
  }
}

async function findPairedVideoIndex({ knex, dirPath, baseName, photoOriginalTimeMs }) {
  const names = makeCandidateNames(baseName, VIDEO_EXTS);
  const rows = await knex('photo_index')
    .select('id', 'filename', 'original_time', 'duration', 'lvp_id')
    .where({ path: dirPath, is_file: 1, type: 2 })
    .whereIn('filename', names)
    .limit(20)
    .catch(() => []);
  if (!rows || rows.length === 0) return null;

  // 仅时长在 (0, 10s) 区间内的视频才视为 Live 视频，避免把同名长视频误配成 Live Photo。
  const candidates = rows.filter(r => {
    const d = Number(r.duration);
    return Number.isFinite(d) && d > 0 && d < LVP_VIDEO_MAX_DURATION_SEC;
  });
  return pickPairedRow(candidates, photoOriginalTimeMs);
}

async function findPairedPhotoIndex({ knex, dirPath, baseName, videoOriginalTimeMs }) {
  const names = makeCandidateNames(baseName, PHOTO_EXTS);
  const rows = await knex('photo_index')
    .select('id', 'filename', 'original_time', 'is_lvp', 'live_filename')
    .where({ path: dirPath, is_file: 1, type: 1 })
    .whereIn('filename', names)
    .andWhere(qb => {
      qb.whereNull('live_filename').orWhere('live_filename', '');
    })
    .limit(20)
    .catch(() => []);
  if (!rows || rows.length === 0) return null;

  const candidates = rows.filter(r => !(r.is_lvp === 1 && r.live_filename));
  return pickPairedRow(candidates, videoOriginalTimeMs);
}

/**
 * 静图入库时尝试绑定同目录下已入库的 Live 视频。
 * @returns {{pairedVideo: Object|null}}
 */
async function handleSeparatedLvpForPhoto({ knex, dirPath, filename, ext, photoOriginalTimeMs, base }) {
  if (!base || base.is_merge_lvp === 1) return { pairedVideo: null };
  if (!PHOTO_EXTS.includes(ext)) return { pairedVideo: null };

  const baseName = path.parse(filename).name;
  const pairedVideo = await findPairedVideoIndex({
    knex,
    dirPath,
    baseName,
    photoOriginalTimeMs,
  });
  if (!pairedVideo) return { pairedVideo: null };

  base.is_lvp = 1;
  base.is_merge_lvp = 0;
  base.live_filename = pairedVideo.filename;
  if (pairedVideo.lvp_id) base.lvp_id = String(pairedVideo.lvp_id);
  return { pairedVideo };
}

/**
 * 视频入库时尝试绑定同目录下已入库的静图，并把视频行删除（合并进静图索引）。
 * @returns {{matched: boolean, pairedPhotoId?: number}}
 */
async function handleSeparatedLvpForVideo({
  knex,
  dirPath,
  filename,
  ext,
  videoOriginalTimeMs,
  duration,
  videoLvpId,
}) {
  if (!VIDEO_EXTS.includes(ext)) return { matched: false };

  const contentId = videoLvpId ? String(videoLvpId).trim() : '';
  // 只认时长在 (0, 10s) 区间内的视频，避免把普通长视频误配成 Live Photo。
  if (!Number.isFinite(duration) || duration <= 0 || duration >= LVP_VIDEO_MAX_DURATION_SEC) {
    return { matched: false };
  }

  const baseName = path.parse(filename).name;
  const pairedPhoto = await findPairedPhotoIndex({
    knex,
    dirPath,
    baseName,
    videoOriginalTimeMs,
  });
  if (!pairedPhoto) return { matched: false };

  const patch = {
    is_lvp: 1,
    is_merge_lvp: 0,
    live_filename: filename,
    check_time: Date.now(),
  };
  if (contentId) patch.lvp_id = contentId;

  await knex('photo_index')
    .where({ id: pairedPhoto.id })
    .update(patch)
    .catch(() => {});

  return { matched: true, pairedPhotoId: pairedPhoto.id };
}

module.exports = {
  applyMergeLvpFlags,
  handleSeparatedLvpForPhoto,
  handleSeparatedLvpForVideo,
  makeCandidateNames,
  hasLvpId,
};
