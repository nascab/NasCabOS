'use strict';
/**
 * 浏览器能不能直连播放这个源
 *
 * 需要区分两件常被混为一谈的事：
 *   1) mp4 容器装得下哪些编码（AC3 / E-AC3 装得下）
 *   2) 浏览器解得了哪些编码（桌面 Chrome / Firefox 解不了 AC3）
 * 原实现的 _isMp4CompatibleAudioCodec 回答的是 1，却被当成 2 使用，于是 AC3 / E-AC3
 * 源被原样 copy 给浏览器，播放器只能报 MEDIA_ERR_SRC_NOT_SUPPORTED。
 *
 * 本模块只回答「主流浏览器交集」这一参考结论，供 /info 返回 directPlay 信息以及服务端
 * copy 路径判断音频是否要转码；视频编码是否强制重编码仍由客户端结合自身能力
 * （MediaSource.isTypeSupported 等）决定——HEVC 在部分浏览器/平台可硬解，服务端一刀切会误伤。
 */

/**
 * 桌面 + 移动主流浏览器都能解的音频编码（取交集，宁少不多）
 * 只保留 mp4 容器内各浏览器都稳定的两个：opus / flac / alac / vorbis 在 Safari 或部分
 * 容器组合下不受支持，mp2 浏览器基本不支持。把它们算作可解会让 copy 后的音轨直接黑屏，
 * 而判为不可解的代价只是把音轨转成 AAC。
 */
const WEB_AUDIO_CODECS = new Set(['aac', 'mp3']);

/** 桌面 + 移动主流浏览器都能解的视频编码 */
const WEB_VIDEO_CODECS = new Set(['h264', 'vp8', 'vp9', 'av1']);

/** H.264 中浏览器普遍不支持的 profile（10bit / 4:2:2 / 4:4:4） */
const H264_UNPLAYABLE_PROFILES = ['high 10', 'high 4:2:2', 'high 4:4:4'];

/** 编码名 → 可读文案 */
const CODEC_LABELS = {
  h264: 'H.264 / AVC',
  hevc: 'HEVC / H.265',
  vp8: 'VP8',
  vp9: 'VP9',
  av1: 'AV1',
  mpeg4: 'MPEG-4 Part 2',
  mpeg2video: 'MPEG-2',
  theora: 'Theora',
  wmv3: 'WMV3',
  msmpeg4v3: 'MS-MPEG4 v3',
  aac: 'AAC',
  mp3: 'MP3',
  mp2: 'MP2',
  opus: 'Opus',
  vorbis: 'Vorbis',
  flac: 'FLAC',
  alac: 'ALAC',
  ac3: 'AC3 / 杜比数字',
  eac3: 'E-AC3 / 杜比数字+',
  ec3: 'E-AC3 / 杜比数字+',
  dts: 'DTS',
  truehd: 'Dolby TrueHD',
  pcm_s16le: 'PCM',
  pcm_s24le: 'PCM',
  pcm_s32le: 'PCM',
  wmav2: 'WMA',
  cook: 'RealAudio',
};

function normalizeCodec(name) {
  if (name === undefined || name === null) return '';
  return String(name).trim().toLowerCase();
}

/** ffprobe 的 codec_name 偶尔带 '-generic' 之类的尾巴，取主干 */
function codecStem(name) {
  const c = normalizeCodec(name);
  if (!c) return '';
  const m = /^([a-z0-9]+)/.exec(c);
  return m ? m[1] : c;
}

function codecLabel(name) {
  const c = normalizeCodec(name);
  if (!c) return '未知编码';
  return CODEC_LABELS[c] || CODEC_LABELS[codecStem(c)] || c.toUpperCase();
}

/** 视频编码能否直连播放（探测不到时按能放处理，避免误杀） */
function isWebPlayableVideoCodec(codec, profile) {
  const c = codecStem(codec);
  if (!c) return true;
  if (!WEB_VIDEO_CODECS.has(c)) return false;
  if (c === 'h264') {
    const p = normalizeCodec(profile);
    if (p && H264_UNPLAYABLE_PROFILES.some(bad => p.includes(bad))) return false;
  }
  return true;
}

/** 音频编码能否直连播放（探测不到时按能放处理） */
function isWebPlayableAudioCodec(codec) {
  const c = codecStem(codec);
  if (!c) return true;
  return WEB_AUDIO_CODECS.has(c);
}

/** 从 ffprobe 的 streams 里挑出主视频轨与全部音频轨 */
function pickStreams(streams) {
  const list = Array.isArray(streams) ? streams.filter(s => s && typeof s === 'object') : [];
  const video = list.find(s => s.codec_type === 'video') || null;
  const audio = list.filter(s => s.codec_type === 'audio');
  return { video, audio };
}

/**
 * 判断这个源能不能原样推给浏览器
 * @param {Array<object>} streams ffprobe streams
 * @returns {{ok:boolean, videoCopy:boolean, audioCopy:boolean, videoCodec:string, audioCodecs:string[], reason:string, note:string}}
 */
function analyzeDirectPlay(streams) {
  const { video, audio } = pickStreams(streams);
  const videoCodec = video ? normalizeCodec(video.codec_name) : '';
  const videoProfile = video ? String(video.profile || '') : '';
  const audioCodecs = audio.map(s => normalizeCodec(s.codec_name)).filter(Boolean);

  const videoCopy = isWebPlayableVideoCodec(videoCodec, videoProfile);
  const badAudio = audio.find(s => !isWebPlayableAudioCodec(s.codec_name));
  const audioCopy = !badAudio;

  const reasons = [];
  if (!videoCopy) reasons.push('video:' + (videoCodec || 'unknown'));
  if (!audioCopy) reasons.push('audio:' + normalizeCodec(badAudio && badAudio.codec_name));

  let note = '';
  if (!videoCopy) {
    note = `视频编码 ${codecLabel(videoCodec)} 浏览器不支持`;
  } else if (!audioCopy) {
    note = `音频编码 ${codecLabel(badAudio && badAudio.codec_name)} 浏览器不支持`;
  }

  return {
    ok: videoCopy && audioCopy,
    videoCopy,
    audioCopy,
    videoCodec,
    audioCodecs,
    reason: reasons.join(','),
    note,
  };
}

/** 编码 → MediaSource codec 字符串，供前端做能力实测 */
const VIDEO_CODEC_STRINGS = {
  h264: 'avc1.640028',
  hevc: 'hvc1.1.6.L93.B0',
  vp8: 'vp8',
  vp9: 'vp9',
  av1: 'av01.0.08M.08',
  mpeg4: 'mp4v.20.9',
};

const AUDIO_CODEC_STRINGS = {
  aac: 'mp4a.40.2',
  mp3: 'mp4a.40.34',
  ac3: 'ac-3',
  eac3: 'ec-3',
  ec3: 'ec-3',
  opus: 'opus',
  vorbis: 'vorbis',
  flac: 'flac',
  alac: 'alac',
};

function videoCodecString(codec) {
  return VIDEO_CODEC_STRINGS[codecStem(codec)] || '';
}

function audioCodecString(codec) {
  return AUDIO_CODEC_STRINGS[codecStem(codec)] || '';
}

/**
 * 生成给前端实测的 mime 候选（浏览器都说不能播才算不能直连）
 * @param {{videoCodec?:string, audioCodecs?:string[]}} src
 * @returns {string[]}
 */
function mimeCandidates(src) {
  const v = videoCodecString(src && src.videoCodec);
  if (!v) return [];
  const audios = (src && Array.isArray(src.audioCodecs) ? src.audioCodecs : [])
    .map(audioCodecString)
    .filter(Boolean);
  const out = [`video/mp4; codecs="${v}"`];
  audios.forEach(a => out.push(`video/mp4; codecs="${v},${a}"`));
  return out;
}

module.exports = {
  isWebPlayableAudioCodec,
  analyzeDirectPlay,
  mimeCandidates,
};
