/**
 * “忽略本地代理”全局配置，对齐 Flutter ProxyBypassConfig。
 *
 * 开启后网络请求强制直连（usingProxy=false）；关闭后使用系统代理，
 * 但回环地址始终直连——回环请求的目标就是本机，交给本地代理必然绕外一圈
 * 且常被代理拒绝（主流浏览器同样默认对回环地址绕过代理）。
 */
export class ProxyBypassConfig {
  /** 本地缓存键（PreferencesStore） */
  static readonly cacheKey: string = 'ignore_local_proxy';

  /** 是否让网络请求忽略本地代理（强制直连），默认开启 */
  static enabled: boolean = true;

  /** 判断 url 的主机是否为回环地址（localhost / ::1 / 127.x.x.x） */
  static isLoopbackUrl(url: string): boolean {
    const trimmed = url.trim();
    const m = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/([^/:?#]+)/.exec(trimmed);
    const host = (m !== null ? m[1] : trimmed).toLowerCase();
    if (host === 'localhost' || host === '::1' || host === '[::1]') {
      return true;
    }
    return host.startsWith('127.');
  }

  /** 本次请求是否走系统代理（http.HttpRequestOptions.usingProxy） */
  static usingProxy(url: string): boolean {
    return !ProxyBypassConfig.enabled && !ProxyBypassConfig.isLoopbackUrl(url);
  }
}
