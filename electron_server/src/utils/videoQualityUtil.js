'use strict';
/**
 * 视频清晰度档位
 *
 * 原 /api/videoPlayer/transcode 只接受 width / resolution / bitrate 三个裸参数，
 * resolution 还只认 "1920x1080" 这种 WxH 写法——传 "1080p" 会被静默忽略，
 * 且没有统一的档位表与码率峰值控制（-maxrate/-bufsize）。
 * 这里把档位收敛成一份定义，/transcode 与 /stream-mp4 共用，前端只认档位 key。
 */

/** 档位表。width 为 0 表示「不缩放」（原画）。 */
const QUALITY_TIERS = [
  { key: 'original', label: '原画', width: 0, height: 0, bitrate: '', desc: '不转码，按源文件播放' },
  { key: '1080p', label: '1080P', width: 1920, height: 1080, bitrate: '6000k', desc: '全高清' },
  { key: '720p', label: '720P', width: 1280, height: 720, bitrate: '3000k', desc: '高清' },
  { key: '480p', label: '480P', width: 854, height: 480, bitrate: '1200k', desc: '标清' },
  { key: '360p', label: '360P', width: 640, height: 360, bitrate: '600k', desc: '流畅' },
];

const TIER_BY_KEY = new Map(QUALITY_TIERS.map(t => [t.key, t]));

/** 别名 → 档位 key，大小写不敏感 */
const KEY_ALIASES = {
  original: 'original',
  source: 'original',
  raw: 'original',
  auto: 'original',
  origin: 'original',
  '1080p': '1080p',
  '1080': '1080p',
  fhd: '1080p',
  fullhd: '1080p',
  '1920x1080': '1080p',
  '720p': '720p',
  '720': '720p',
  hd: '720p',
  '1280x720': '720p',
  '480p': '480p',
  '480': '480p',
  '854x480': '480p',
  '360p': '360p',
  '360': '360p',
  '640x360': '360p',
};

/**
 * 把各种写法归一成档位 key
 * @param {*} input
 * @returns {string|null} 无法识别返回 null
 */
function normalizeQualityKey(input) {
  if (input === undefined || input === null) return null;
  const raw = String(input).trim().toLowerCase();
  if (!raw) return null;
  if (KEY_ALIASES[raw]) return KEY_ALIASES[raw];
  const m = /^(\d{3,4})\s*[pi]?$/.exec(raw);
  if (m) {
    const byHeight = QUALITY_TIERS.find(t => t.height === Number(m[1]));
    if (byHeight) return byHeight.key;
  }
  return null;
}

/** 码率字符串转 bps，失败返回 0 */
function bitrateToBps(bitrate) {
  if (bitrate === undefined || bitrate === null || bitrate === '') return 0;
  if (typeof bitrate === 'number' && Number.isFinite(bitrate)) return Math.floor(bitrate);
  const s = String(bitrate)
    .trim()
    .toLowerCase()
    .replace(/bps$/, '')
    .replace(/b$/, '');
  const m = /^([\d.]+)\s*([kmg]?)$/.exec(s);
  if (!m) return 0;
  const n = Number(m[1]);
  if (!Number.isFinite(n) || n <= 0) return 0;
  const unit = m[2] || '';
  const mult = unit === 'g' ? 1e9 : unit === 'm' ? 1e6 : unit === 'k' ? 1e3 : 1;
  return Math.floor(n * mult);
}

/**
 * 给定源分辨率，返回可选档位表
 * @param {{width?:number, height?:number}} source
 */
function listQualities(source) {
  const srcW = Number(source && source.width) || 0;
  const srcH = Number(source && source.height) || 0;
  const recommendedKey = pickRecommendedKey(srcW, srcH);

  return QUALITY_TIERS.map(tier => {
    const isOriginal = tier.key === 'original';
    const tooSmall = !isOriginal && srcW > 0 && tier.width > srcW;
    const upscale = !isOriginal && srcH > 0 && tier.height > srcH;
    return {
      key: tier.key,
      label: tier.label,
      width: tier.width,
      height: tier.height,
      bitrate: tier.bitrate,
      desc: tier.desc,
      available: !tooSmall,
      upscale,
      recommended: tier.key === recommendedKey,
    };
  });
}

/** 不超过源宽度的最高档位；源分辨率未知时退回 720p */
function pickRecommendedKey(srcW, srcH) {
  const w = Number(srcW) || 0;
  const h = Number(srcH) || 0;
  if (w <= 0 && h <= 0) return '720p';
  for (const tier of QUALITY_TIERS) {
    if (tier.key === 'original') continue;
    if (w > 0 && tier.width <= w) return tier.key;
    if (w <= 0 && h > 0 && tier.height <= h) return tier.key;
  }
  return '360p';
}

/**
 * 档位 → 缩放与码率参数
 * @param {string} key
 * @returns {null|{key,width,height,bitrate}} 原画返回 null
 */
function resolveQuality(key) {
  const k = normalizeQualityKey(key);
  if (!k || k === 'original') return null;
  const tier = TIER_BY_KEY.get(k);
  if (!tier) return null;
  return {
    key: tier.key,
    width: tier.width,
    height: tier.height,
    bitrate: tier.bitrate,
  };
}

/**
 * 峰值码率约束（VBV）：maxrate = 1.5x、bufsize = 2x 目标码率。
 * 没有它 x264 会在复杂场景冲到远超目标码率，流式播放带宽抖动。
 * 必须按「最终生效的 bitrate」推导：若按档位码率推导，客户端同时传 quality 与更大的
 * bitrate 时会出现 maxrate < bitrate，x264 会告警并把画质压到 maxrate。
 * @param {string|number} bitrate
 * @returns {null|{maxrate:string,bufsize:string}} 码率无法解析时返回 null
 */
function rateControl(bitrate) {
  const bps = bitrateToBps(bitrate);
  if (bps <= 0) return null;
  return {
    maxrate: `${Math.round((bps * 1.5) / 1000)}k`,
    bufsize: `${Math.round((bps * 2) / 1000)}k`,
  };
}

/** 缩放滤镜：按宽等比，高取偶数（x264 要求 yuv420p 边长为偶数） */
function scaleFilter(width) {
  const w = Number(width);
  if (!Number.isFinite(w) || w <= 0) return null;
  return `scale=w=${Math.floor(w)}:h=-2`;
}

module.exports = {
  normalizeQualityKey,
  resolveQuality,
  listQualities,
  scaleFilter,
  rateControl,
};
