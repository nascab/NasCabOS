import { http } from '@kit.NetworkKit';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import fs from '@ohos.file.fs';
import { APIClient } from '../../core/network/APIClient';
import { NetworkConfig } from '../../core/network/NetworkConfig';
import { AppTheme } from '../../core/theme/AppTheme';
import { L10n } from '../../core/localization/L10n';
import { P2PService } from '../../p2p/P2PService';
import { P2pChannelUtil } from '../../p2p/P2pProtocol';
import { HeaderMap } from '../HeaderMap';

const THUMB_LOG_DOMAIN: number = 0x8801;
const THUMB_LOG_TAG: string = 'TinyThumb';

/**
 * 统一图片加载器（对齐 Flutter CustomExtendedImage 能力）：
 * Bearer header 下载 → 磁盘缓存（cacheDir/app_images）→ 内存 LRU（按字节上限）→ PixelMap；
 * 同 URL 请求去重（inflight 复用），失败抛错由组件呈现占位/重试。
 */

/** 内存缓存条目（按字节上限淘汰最旧） */
class MemoryEntry {
  pixelMap: PixelMap;
  bytes: number;
  /** 是否仍驻留内存缓存；被淘汰但仍有组件展示时为 false */
  cached: boolean = true;
  /** 展示中组件的引用计数（缓存自身不计）；归零且已淘汰时释放 native 内存 */
  refs: number = 0;

  constructor(pixelMap: PixelMap) {
    this.pixelMap = pixelMap;
    this.bytes = pixelMap.getPixelBytesNumber();
  }
}

/** 进行中的下载任务：等待者计数（组件）+ 取消令牌（最后一个等待者离开时中断网络） */
class InflightRequest {
  promise: Promise<PixelMap> = new Promise<PixelMap>((): void => {
  });
  waiters: number = 0;
  cancelled: boolean = false;
  /** 当前实际占用的 http 请求，取消时 destroy 立即中断 */
  httpReq?: http.HttpRequest;
  /** tiny 202/404 退避等待定时器，取消时立即唤醒轮询协程 */
  retryTimer: number = -1;
  /** 退避等待的唤醒函数（与 retryTimer 配对，取消时立即结束休眠） */
  cancelWait?: () => void;
}

export class AppImageLoader {
  /** 内存上限 96MB（移动端设备预算） */
  private static readonly memoryMaxBytes: number = 96 * 1024 * 1024;
  /**
   * 全部已知条目：既包含驻留缓存的，也包含已被淘汰但仍被组件展示的。
   * 淘汰的 PixelMap 不能立即 release（正在显示会黑屏/异常），引用计数归零才释放 native 内存。
   */
  private static readonly entries: Map<string, MemoryEntry> = new Map();
  private static cachedBytes: number = 0;
  private static readonly inflight: Map<string, InflightRequest> = new Map();
  /** 下载+解码并发上限，防止快速滚动/日期跳转时瞬时并发打满连接与内存导致缩略图失败 */
  private static readonly maxJobs: number = 6;
  private static activeJobs: number = 0;
  private static waitQueue: (() => void)[] = [];
  private static cacheDir: string = '';

  /**
   * tiny 缩略图退避重试配置（对齐 Flutter _kTiny404MaxRetries / _kTiny404InitialDelay）。
   * 仅 tiny 接口的 404（文件不存在/海报缺失）与 202（服务端按需生成中）可重试：
   * 500ms×2^n 共 5 次（约 15.5s），耗尽后按失败处理。
   * 其余错误（5xx、网络断连、超时、鉴权等）一律立即失败，与 Flutter _isTinyPendingError 一致，
   * 避免组件长时间停在 loading。
   */
  static readonly TINY_MAX_RETRIES: number = 5;
  static readonly TINY_INITIAL_DELAY_MS: number = 500;

  /** 是否 tiny 缩略图接口 URL（对齐 Flutter _isTinyUrl：服务端可能异步生成中返回 404/202） */
  static isTinyUrl(url: string): boolean {
    return url.includes('/api/file/tiny');
  }

  /** tiny 失败分类（对齐 Flutter _isTinyPendingError）：1=404/202 可重试；0=终态立即失败 */
  private static classifyTinyError(url: string, error: Object): number {
    if (!AppImageLoader.isTinyUrl(url)) {
      return 0;
    }
    const s = `${error}`;
    if (s.includes('image_http_404') || s.includes('image_http_202')) {
      return 1;
    }
    return 0;
  }

  /** 由 AppImage 组件注入应用缓存目录（getContext(this).cacheDir） */
  static initCacheDir(dir: string): void {
    if (AppImageLoader.cacheDir.length > 0 || dir.length === 0) {
      return;
    }
    AppImageLoader.cacheDir = `${dir}/app_images`;
    try {
      if (!fs.accessSync(AppImageLoader.cacheDir)) {
        fs.mkdirSync(AppImageLoader.cacheDir, true);
      }
      // 清理历史污染文件（早期版本 sha256 返回 Promise，所有 URL 共用同一个缓存文件）
      const poisoned = `${AppImageLoader.cacheDir}/[object Promise]`;
      if (fs.accessSync(poisoned)) {
        fs.unlinkSync(poisoned);
      }
    } catch (_e) {
      // 目录创建失败时禁用磁盘缓存（仅内存）
      AppImageLoader.cacheDir = '';
    }
  }

  /** 组件展示用加载（计入等待者）：内存 → 磁盘 → 网络（带 Bearer header），同 URL 去重 */
  static load(url: string): Promise<PixelMap> {
    const hit = AppImageLoader.entries.get(url);
    if (hit !== undefined) {
      // LRU touch：驻留缓存的条目移到末尾；已被淘汰但仍被持有的保持原位
      if (hit.cached) {
        AppImageLoader.entries.delete(url);
        AppImageLoader.entries.set(url, hit);
      }
      return Promise.resolve(hit.pixelMap);
    }
    let req = AppImageLoader.inflight.get(url);
    if (req !== undefined) {
      req.waiters++;
      return req.promise;
    }
    req = AppImageLoader.startInflight(url, 1);
    return req.promise;
  }

  /**
   * 预取（不占用等待者名额）：仅用于相邻页/全景探测等“加载完进缓存即可”的场景。
   * 组件随后若需要应继续调用 load 等待同一 promise。
   */
  static prefetch(url: string): void {
    if (AppImageLoader.entries.has(url) || AppImageLoader.inflight.has(url)) {
      return;
    }
    AppImageLoader.startInflight(url, 0);
  }

  /** 非组件等待者（全景探测等）拿到结果后释放名额，绝不中断下载 */
  static detach(url: string): void {
    const req = AppImageLoader.inflight.get(url);
    if (req !== undefined && req.waiters > 0) {
      req.waiters--;
    }
  }

  /**
   * 组件放弃某个 URL（页面销毁/切走）：等待者归零且任务仍在进行时中断网络请求，
   * 防止整页销毁后队列里的数百个源文件继续下载（图片浏览器返回时间轴后的请求风暴）。
   * 已被其他组件共享的任务不会被中断。
   */
  static cancelLoad(url: string): void {
    if (url.length === 0) {
      return;
    }
    const req = AppImageLoader.inflight.get(url);
    if (req === undefined) {
      return;
    }
    req.waiters--;
    if (req.waiters > 0) {
      return;
    }
    req.cancelled = true;
    AppImageLoader.inflight.delete(url);
    if (req.retryTimer >= 0) {
      clearTimeout(req.retryTimer);
      req.retryTimer = -1;
    }
    if (req.cancelWait !== undefined) {
      const wake = req.cancelWait;
      req.cancelWait = undefined;
      wake();
    }
    if (req.httpReq !== undefined) {
      try {
        req.httpReq.destroy();
      } catch (_e) {
        // 请求可能已结束
      }
    }
  }

  private static startInflight(url: string, waiters: number): InflightRequest {
    const req = new InflightRequest();
    req.waiters = waiters;
    const promise = AppImageLoader.doLoad(url, req)
      .then((pm: PixelMap): PixelMap => {
        AppImageLoader.inflight.delete(url);
        if (!req.cancelled) {
          AppImageLoader.store(url, pm);
        }
        return pm;
      })
      .catch((e: Object): never => {
        AppImageLoader.inflight.delete(url);
        throw e instanceof Error ? e : new Error(`${e}`);
      });
    req.promise = promise;
    AppImageLoader.inflight.set(url, req);
    return req;
  }

  /** 组件开始展示某 URL 的 PixelMap 时持有引用 */
  static retain(url: string): void {
    const e = AppImageLoader.entries.get(url);
    if (e !== undefined) {
      e.refs++;
    }
  }

  /** 组件停止展示时释放引用；缓存已淘汰且无人持有时立即回收 native 内存 */
  static release(url: string): void {
    if (url.length === 0) {
      return;
    }
    const e = AppImageLoader.entries.get(url);
    if (e === undefined) {
      return;
    }
    e.refs--;
    if (e.refs <= 0 && !e.cached) {
      try {
        e.pixelMap.release();
      } catch (_err) {
        // 已释放则忽略
      }
      AppImageLoader.entries.delete(url);
    }
  }

  private static async acquireJob(): Promise<void> {
    if (AppImageLoader.activeJobs < AppImageLoader.maxJobs) {
      AppImageLoader.activeJobs++;
      return;
    }
    await new Promise<void>((resolve): void => {
      AppImageLoader.waitQueue.push(resolve);
    });
    AppImageLoader.activeJobs++;
  }

  private static releaseJob(): void {
    AppImageLoader.activeJobs--;
    const next = AppImageLoader.waitQueue.shift();
    if (next !== undefined) {
      next();
    }
  }

  private static store(url: string, pixelMap: PixelMap): void {
    const entry = new MemoryEntry(pixelMap);
    AppImageLoader.entries.set(url, entry);
    AppImageLoader.cachedBytes += entry.bytes;
    while (AppImageLoader.cachedBytes > AppImageLoader.memoryMaxBytes) {
      if (!AppImageLoader.evictOldest()) {
        break;
      }
    }
  }

  /** 淘汰最旧的驻留条目；返回是否找到可淘汰项 */
  private static evictOldest(): boolean {
    const iter = AppImageLoader.entries.keys();
    let result = iter.next();
    while (!result.done) {
      const key = result.value;
      const victim = AppImageLoader.entries.get(key);
      if (victim !== undefined && victim.cached) {
        victim.cached = false;
        AppImageLoader.cachedBytes -= victim.bytes;
        if (victim.refs <= 0) {
          try {
            victim.pixelMap.release();
          } catch (_err) {
            // 已释放则忽略
          }
          AppImageLoader.entries.delete(key);
        }
        return true;
      }
      result = iter.next();
    }
    return false;
  }

  private static async doLoad(url: string, req: InflightRequest): Promise<PixelMap> {
    // 磁盘缓存为异步本地 IO，不占用网络/解码并发槽
    let buffer: ArrayBuffer | undefined = await AppImageLoader.readDisk(url);
    if (!buffer || buffer.byteLength === 0) {
      buffer = await AppImageLoader.downloadWithRetry(url, req);
      if (req.cancelled) {
        // 网络已中断/放弃：不落盘、不解码
        throw new Error('image_cancelled');
      }
      await AppImageLoader.writeDisk(url, buffer);
    }
    if (req.cancelled) {
      throw new Error('image_cancelled');
    }
    await AppImageLoader.acquireJob();
    try {
      return await AppImageLoader.decode(buffer);
    } finally {
      AppImageLoader.releaseJob();
    }
  }

  /**
   * 带 tiny 退避重试的下载（对齐 Flutter _scheduleTiny404Retry）：
   * - 仅 tiny 的 404/202 重试 5 次（500ms×2^n），耗尽后抛最后一次错误；
   * - 其余错误（5xx/网络/超时/鉴权/非 tiny 的任何错误）立即失败，不做长轮询；
   * - 每次尝试单独占用并发槽，退避休眠期间释放，避免重试饿死其他图片加载；
   * - 组件销毁不取消（成功结果落盘预热缓存），仅 URL 切换/大图放弃时由 cancelLoad 中断。
   */
  private static async downloadWithRetry(url: string, req: InflightRequest): Promise<ArrayBuffer> {
    let attempt = 0;
    while (true) {
      if (req.cancelled) {
        throw new Error('image_cancelled');
      }
      let buffer: ArrayBuffer | undefined;
      let retryKind = 0;
      let lastError: Error = new Error('image_failed');
      await AppImageLoader.acquireJob();
      try {
        buffer = await AppImageLoader.downloadOnce(url, req);
      } catch (e) {
        lastError = e instanceof Error ? e : new Error(`${e}`);
        if (lastError.message === 'image_cancelled') {
          throw lastError;
        }
        retryKind = AppImageLoader.classifyTinyError(url, e as Object);
      } finally {
        AppImageLoader.releaseJob();
      }
      if (buffer !== undefined) {
        if (attempt > 0) {
          hilog.info(THUMB_LOG_DOMAIN, THUMB_LOG_TAG, 'tiny ok after %{public}d attempts', attempt + 1);
        }
        return buffer;
      }
      if (retryKind === 0) {
        hilog.warn(THUMB_LOG_DOMAIN, THUMB_LOG_TAG, 'image terminal error: %{public}s', lastError.message);
        throw lastError;
      }
      if (attempt >= AppImageLoader.TINY_MAX_RETRIES) {
        hilog.warn(THUMB_LOG_DOMAIN, THUMB_LOG_TAG, 'tiny give up after %{public}d retries, last=%{public}s',
          attempt + 1, lastError.message);
        throw lastError;
      }
      const delayMs = AppImageLoader.TINY_INITIAL_DELAY_MS * (1 << attempt);
      if (attempt === 0 || attempt === 1) {
        hilog.info(THUMB_LOG_DOMAIN, THUMB_LOG_TAG,
          'tiny pending attempt=%{public}d err=%{public}s retryIn=%{public}dms',
          attempt + 1, lastError.message, delayMs);
      }
      await AppImageLoader.pause(delayMs, req);
      if (req.cancelled) {
        throw new Error('image_cancelled');
      }
      attempt++;
    }
  }

  /** 可被取消立即唤醒的休眠（退避等待期间不占用事件循环之外的资源） */
  private static pause(delayMs: number, req: InflightRequest): Promise<void> {
    return new Promise<void>((resolve): void => {
      req.cancelWait = (): void => {
        resolve();
      };
      req.retryTimer = setTimeout((): void => {
        req.retryTimer = -1;
        req.cancelWait = undefined;
        resolve();
      }, delayMs);
    });
  }

  private static async downloadOnce(url: string, req: InflightRequest): Promise<ArrayBuffer> {
    // P2P 模式下图片 URL 使用 p2p.local，网络栈无法解析该主机名（CURLcode 6），
    // 需与壁纸/播放一致改走 WebRTC 数据通道直接取字节
    if (url.startsWith(NetworkConfig.P2P_BASE_URL)) {
      return AppImageLoader.downloadViaP2p(url, req);
    }
    return AppImageLoader.downloadViaHttp(url, req);
  }

  private static async downloadViaHttp(url: string, req: InflightRequest): Promise<ArrayBuffer> {
    const token = (APIClient.getInstance().state.accessToken ?? '').trim();
    const headers: Record<string, string> = {};
    if (token.length > 0) {
      headers['Authorization'] = `Bearer ${token}`;
    }
    const httpReq = http.createHttp();
    req.httpReq = httpReq;
    try {
      const resp = await httpReq.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 60000,
        // 原图常超过默认 5MB 响应上限（超限直接报错），放宽到模块最大值 100MB
        maxLimit: 100 * 1024 * 1024,
        usingProtocol: http.HttpProtocol.HTTP1_1,
        remoteValidation: 'skip',
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        throw new Error(`image_http_${resp.responseCode}`);
      }
      // 202 属 2xx 成功区间但 body 为空（tiny 按需生成中）。必须显式抛错对齐 Flutter
      // direct_image_http_202，否则 resp.result 为 undefined 会被当"无异常的失败"跳过全部重试。
      if (resp.responseCode === 202) {
        throw new Error('image_http_202');
      }
      const result = resp.result as ArrayBuffer;
      if (!result || result.byteLength === 0) {
        // 防御：空响应体对 tiny 视为生成中（长轮询），非 tiny 视为终态失败
        throw new Error(AppImageLoader.isTinyUrl(url) ? 'image_http_202' : 'image_failed');
      }
      return result;
    } finally {
      httpReq.destroy();
      req.httpReq = undefined;
    }
  }

  /**
   * P2P 图片下载（对齐 Flutter _loadBytesViaP2pWithRetry）：
   * 仅可重连错误（通道/信令断开）与 502/503/504 最多重试 3 次，重试前尝试恢复连接；
   * 404 等状态码错误不重试，直接抛给上层（tiny 404 由 downloadWithRetry 统一退避）。
   */
  private static async downloadViaP2p(url: string, req: InflightRequest): Promise<ArrayBuffer> {
    let lastError: Error = new Error('image_p2p_failed');
    for (let attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await AppImageLoader.pause(attempt === 1 ? 250 : 800, req);
        if (req.cancelled) {
          throw new Error('image_cancelled');
        }
        try {
          await P2PService.getInstance().ensureConnected(15000);
        } catch (_e) {
          // 恢复失败继续按原错误重试/抛出
        }
      }
      try {
        return await AppImageLoader.downloadViaP2pOnce(url, req);
      } catch (e) {
        lastError = e instanceof Error ? e : new Error(`${e}`);
        if (lastError.message === 'image_cancelled' || !AppImageLoader.isRetryableP2pError(lastError)) {
          throw lastError;
        }
      }
    }
    throw lastError;
  }

  /** 可重试的 P2P 图片错误（对齐 Flutter _isReconnectableP2pError + _isRetryableP2pImageHttpError） */
  private static isRetryableP2pError(e: Error): boolean {
    const s = e.message;
    return s.includes('p2p_not_connected') || s.includes('p2p_disconnected') ||
      s.includes('p2p_dc_closed') || s.includes('p2p_dc_error') || s.includes('p2p_dc_not_open') ||
      s.includes('p2p_ws_error') || s.includes('p2p_ws_closed') || s.includes('p2p_closed') ||
      s.includes('image_http_502') || s.includes('image_http_503') || s.includes('image_http_504');
  }

  /** P2P 图片下载单次尝试：p2p.local 只是逻辑主机名，实际经 WebRTC 数据通道按路径取字节 */
  private static async downloadViaP2pOnce(url: string, req: InflightRequest): Promise<ArrayBuffer> {
    let path = url.substring(NetworkConfig.P2P_BASE_URL.length);
    if (path.length === 0) {
      throw new Error('image_p2p_invalid_url');
    }
    if (!path.startsWith('/')) {
      path = `/${path}`;
    }
    // 通道已切换为直连（P2P 升级/断开）时，用当前 baseUrl 重新解析旧 URL，避免首屏一直失败
    const api = APIClient.getInstance();
    if (!P2PService.getInstance().isConnected) {
      const base = api.baseUrl.trim().replace(/\/+$/, '');
      if (!api.isP2pMode && base.length > 0) {
        return AppImageLoader.downloadViaHttp(`${base}${path}`, req);
      }
      throw new Error('image_p2p_not_connected');
    }
    const headers = new HeaderMap();
    const token = (api.state.accessToken ?? '').trim();
    if (token.length > 0) {
      headers.set('Authorization', `Bearer ${token}`);
    }
    const resp = await P2PService.getInstance().sendOnChannel(
      P2pChannelUtil.resolvePath(path),
      'GET',
      path,
      headers,
      new Uint8Array(0),
      60000
    );
    if (resp.status === 202) {
      throw new Error('image_http_202');
    }
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error(`image_http_${resp.status}`);
    }
    if (resp.bodyBytes.length === 0) {
      throw new Error(AppImageLoader.isTinyUrl(path) ? 'image_http_202' : 'image_failed');
    }
    // 复制为独立缓冲区（bodyBytes 可能持有更大的底层 ArrayBuffer）
    const out = new ArrayBuffer(resp.bodyBytes.length);
    new Uint8Array(out).set(resp.bodyBytes);
    return out;
  }

  private static diskPath(url: string): string {
    return `${AppImageLoader.cacheDir}/${AppImageLoader.hashKey(url)}_${url.length}`;
  }

  /** 同步 64 位双种子 FNV-1a 哈希（碰撞概率可忽略）。不能用 async crypto：Promise 插值会令所有 URL 共用一个文件名 */
  private static hashKey(input: string): string {
    let h1 = 0x811c9dc5;
    let h2 = 0x01000193;
    for (let i = 0; i < input.length; i++) {
      const c = input.charCodeAt(i);
      h1 = Math.imul((h1 ^ c) >>> 0, 0x01000193) >>> 0;
      h2 = Math.imul((h2 ^ ((c << 3) | (c >>> 29))) >>> 0, 0x85ebca6b) >>> 0;
    }
    return h1.toString(16).padStart(8, '0') + h2.toString(16).padStart(8, '0');
  }

  /** 磁盘缓存读取（异步 IO：列表滚动时可见缩略图批量加载，同步读文件会阻塞 UI 帧） */
  private static async readDisk(url: string): Promise<ArrayBuffer | undefined> {
    if (AppImageLoader.cacheDir.length === 0) {
      return undefined;
    }
    const path = AppImageLoader.diskPath(url);
    try {
      const stat = await fs.stat(path);
      if (stat.size <= 0) {
        return undefined;
      }
      const file = await fs.open(path, fs.OpenMode.READ_ONLY);
      try {
        const buf = new ArrayBuffer(stat.size);
        await fs.read(file.fd, buf);
        return buf;
      } finally {
        await fs.close(file);
      }
    } catch (_e) {
      return undefined;
    }
  }

  private static async writeDisk(url: string, buffer: ArrayBuffer): Promise<void> {
    if (AppImageLoader.cacheDir.length === 0 || buffer.byteLength === 0) {
      return;
    }
    try {
      const file = await fs.open(AppImageLoader.diskPath(url),
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        await fs.write(file.fd, buffer);
      } finally {
        await fs.close(file);
      }
    } catch (_e) {
      // 磁盘缓存写失败静默忽略
    }
  }

  /** 解码：超过 2560px 的长边按比例缩小，控制内存；异常时确保释放 ImageSource */
  private static async decode(buffer: ArrayBuffer): Promise<PixelMap> {
    const source = image.createImageSource(buffer);
    try {
      const info = await source.getImageInfo();
      const maxEdge = Math.max(info.size.width, info.size.height);
      const options: image.DecodingOptions = {};
      if (maxEdge > 2560) {
        const scale = 2560 / maxEdge;
        options.desiredSize = {
          width: Math.round(info.size.width * scale),
          height: Math.round(info.size.height * scale)
        };
      }
      return await source.createPixelMap(options);
    } finally {
      source.release();
    }
  }
}

/**
 * 统一图片组件（对齐 Flutter CustomExtendedImage）：
 * - 网络图：AppImageLoader 加载（Bearer header + 磁盘/内存缓存 + 去重）
 * - 本地图（file:// 或沙箱路径）：直接 Image 显示
 * - 加载中占位（灰块 + 可选转圈）、失败占位（点击重试）
 * 尺寸由调用方约束；圆角由 imageRadius 处理。
 */
@ComponentV2
export struct AppImage {
  @Param url: string = '';
  @Param objectFit: ImageFit = ImageFit.Cover;
  @Param imageRadius: number = 0;
  /** 加载中是否显示转圈（小缩略图场景可关） */
  @Param showLoadingSpin: boolean = true;
  /**
   * 加载中/失败时是否使用透明背景（列表缩略图场景：底层常驻本地类型图标，
   * 网络图未就绪时直接露出图标，避免长时间灰块；tiny 202 生成可能轮询数十秒）。
   */
  @Param loadingTransparent: boolean = false;
  /** 加载结果回调（成功 true / 失败 false）：用于主图失败切换备选图等场景 */
  @Param onLoaded: (ok: boolean) => void = (_ok: boolean): void => {
  };
  @Local pixelMap: PixelMap | undefined = undefined;
  @Local failed: boolean = false;
  private loadSeq: number = 0;
  /** 最近一次提交给加载器的 URL（组件销毁不取消；URL 切换时用于取消旧的挂起请求） */
  private requestedUrl: string = '';
  /** 当前组件持有展示权的图片 URL（与 AppImageLoader 引用计数配对） */
  private heldUrl: string = '';

  aboutToAppear(): void {
    AppImageLoader.initCacheDir(getContext(this).cacheDir);
    void this.reload();
  }

  /**
   * 组件销毁：仅释放持有的 PixelMap 引用。
   * 不取消挂起的网络请求——tiny 202 轮询继续在后台进行，成功后落盘预热磁盘缓存，
   * 滑回列表/重进页面时直接命中（加载器对 202 有最长 180s 的轮询预算与去重）。
   */
  aboutToDisappear(): void {
    this.releaseHeld();
  }

  /** 组件复用时 url 变化：旧 URL 仍在请求中且无其他等待者时立即中断，再加载新 URL */
  @Monitor('url')
  onUrlChange(): void {
    const previous = this.requestedUrl;
    const current = this.url.trim();
    if (previous.length > 0 && previous !== current) {
      AppImageLoader.cancelLoad(previous);
    }
    void this.reload();
  }

  private isLocal(target: string): boolean {
    return target.length > 0 && !target.startsWith('http://') && !target.startsWith('https://');
  }

  private releaseHeld(): void {
    if (this.heldUrl.length > 0) {
      AppImageLoader.release(this.heldUrl);
      this.heldUrl = '';
    }
  }

  private async reload(): Promise<void> {
    const seq = ++this.loadSeq;
    const target = this.url.trim();
    this.requestedUrl = target;
    if (target.length === 0 || this.isLocal(target)) {
      this.releaseHeld();
      this.pixelMap = undefined;
      this.failed = false;
      return;
    }
    try {
      // tiny 202/404 的退避轮询已内聚在加载器传输层（202 最长轮询 180s），这里只等待最终结果
      const pm = await AppImageLoader.load(target);
      if (seq !== this.loadSeq) {
        return;
      }
      // 先持有新图、再释放旧图，保证缓存条目引用始终平衡
      AppImageLoader.retain(target);
      const previous = this.heldUrl;
      this.heldUrl = target;
      this.pixelMap = pm;
      this.failed = false;
      if (previous.length > 0 && previous !== target) {
        AppImageLoader.release(previous);
      }
      this.onLoaded(true);
    } catch (e) {
      if (seq !== this.loadSeq) {
        return;
      }
      hilog.warn(THUMB_LOG_DOMAIN, THUMB_LOG_TAG, 'AppImage load failed tiny=%{public}s: %{public}s',
        AppImageLoader.isTinyUrl(target) ? '1' : '0', e instanceof Error ? e.message : `${e}`);
      this.releaseHeld();
      this.pixelMap = undefined;
      this.failed = true;
      this.onLoaded(false);
    }
  }

  build() {
    Stack() {
      if (this.isLocal(this.url)) {
        Image(this.url)
          .objectFit(this.objectFit)
          .draggable(false)
          .width('100%')
          .height('100%')
      } else if (this.pixelMap) {
        Image(this.pixelMap)
          .objectFit(this.objectFit)
          .draggable(false)
          .width('100%')
          .height('100%')
      } else if (this.failed) {
        // 失败占位：点击重试
        Column({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(18)
            .fontColor([AppTheme.withAlpha('#FFFFFF', 0.4)])
          Text(L10n.t('tap_to_retry', '点击重试'))
            .fontSize(11)
            .fontColor(AppTheme.withAlpha('#FFFFFF', 0.4))
        }
        .justifyContent(FlexAlign.Center)
        .width('100%')
        .height('100%')
        .onClick(() => {
          void this.reload();
        })
      } else {
        // 加载中占位：loadingTransparent 时留空，露出底层本地类型图标（tiny 生成可能等待数十秒）
        if (!this.loadingTransparent) {
          Column() {
            if (this.showLoadingSpin) {
              LoadingProgress()
                .width(26)
                .height(26)
                .color(AppTheme.withAlpha('#FFFFFF', 0.35))
            }
          }
          .justifyContent(FlexAlign.Center)
          .width('100%')
          .height('100%')
        }
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.loadingTransparent && this.pixelMap === undefined ?
      Color.Transparent :
      AppTheme.withAlpha(AppTheme.current().onSurface, 0.08))
    .borderRadius(this.imageRadius)
    .clip(true)
  }
}
