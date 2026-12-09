/**
 * 服务器平台图标（Windows / macOS / Linux），矢量绘制，任意尺寸清晰。
 *
 * 对齐 Flutter ServerPlatformIcon：浅色圆角底板 + 品牌字形
 * （Windows 蓝色四宫格、macOS 苹果剪影、Linux 企鹅）。
 * 字形坐标与配色均按 Flutter _PlatformGlyphPainter 的 24x24 设计稿移植。
 */

const DESIGN_SIZE: number = 24;
const WINDOWS_BLUE: string = '#0078D4';
const INK: string = '#1C1C1E';
const TUX_ORANGE: string = '#FF9F0A';
/** 底板色：认证模块固定暗色，取 white@0.94 */
const TILE_COLOR: string = '#F0FFFFFF';

@ComponentV2
export struct ServerPlatformIcon {
  @Param platform: string = '';
  /** 图标尺寸（不可命名为 size：与自定义组件通用属性 size() 冲突） */
  @Param iconSize: number = 22;

  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private ready: boolean = false;

  @Monitor('platform', 'iconSize')
  onParamsChanged(): void {
    this.draw();
  }

  build() {
    Column() {
      Canvas(this.ctx)
        .width(this.iconSize)
        .height(this.iconSize)
        .onReady(() => {
          this.ready = true;
          this.draw();
        })
    }
    .width(this.iconSize)
    .height(this.iconSize)
    .borderRadius(this.iconSize * 0.26)
    .backgroundColor(TILE_COLOR)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  private draw(): void {
    if (!this.ready) {
      return;
    }
    const ctx = this.ctx;
    const glyph = this.iconSize * 0.66;
    ctx.clearRect(0, 0, this.iconSize, this.iconSize);
    ctx.save();
    // 字形绘制在 24x24 设计稿坐标内，等比缩放后居中于底板
    ctx.translate((this.iconSize - glyph) / 2, (this.iconSize - glyph) / 2);
    ctx.scale(glyph / DESIGN_SIZE, glyph / DESIGN_SIZE);
    switch (ServerPlatformIcon.kindOf(this.platform)) {
      case 'windows':
        this.drawWindows(ctx);
        break;
      case 'macos':
        this.drawMacos(ctx);
        break;
      default:
        this.drawLinux(ctx);
        break;
    }
    ctx.restore();
  }

  private static kindOf(platform: string): string {
    switch (platform.toLowerCase().trim()) {
      case 'win32':
      case 'windows':
        return 'windows';
      case 'darwin':
      case 'macos':
      case 'mac':
        return 'macos';
      default:
        return 'linux';
    }
  }

  /** Windows：四宫格窗格 */
  private drawWindows(ctx: CanvasRenderingContext2D): void {
    const gap = 1.5;
    const pane = 8.25;
    const origin = 3.0;
    const radius = 1.2;
    const offsets: number[] = [0, pane + gap];
    const path = new Path2D();
    for (const dx of offsets) {
      for (const dy of offsets) {
        path.roundRect(origin + dx, origin + dy, pane, pane, radius);
      }
    }
    ctx.fillStyle = WINDOWS_BLUE;
    ctx.fill(path);
  }

  /** macOS：苹果剪影（右侧咬口 + 顶部叶片） */
  private drawMacos(ctx: CanvasRenderingContext2D): void {
    const body = new Path2D();
    body.moveTo(12, 7.4);
    body.bezierCurveTo(13.5, 5.8, 16.0, 5.3, 17.8, 6.5);
    body.bezierCurveTo(20.3, 8.2, 21.0, 11.8, 19.9, 14.8);
    body.bezierCurveTo(19.0, 17.4, 17.3, 20.8, 15.4, 20.8);
    body.bezierCurveTo(14.3, 20.8, 13.5, 20.0, 12, 20.0);
    body.bezierCurveTo(10.5, 20.0, 9.7, 20.8, 8.6, 20.8);
    body.bezierCurveTo(6.7, 20.8, 5.0, 17.4, 4.1, 14.8);
    body.bezierCurveTo(3.0, 11.8, 3.7, 8.2, 6.2, 6.5);
    body.bezierCurveTo(8.0, 5.3, 10.5, 5.8, 12, 7.4);
    body.closePath();

    const bite = new Path2D();
    bite.ellipse(21.4, 11.6, 3.1, 3.1, 0, 0, Math.PI * 2);

    const leaf = new Path2D();
    leaf.moveTo(12.2, 6.6);
    leaf.bezierCurveTo(12.1, 4.3, 13.7, 2.6, 16.0, 2.3);
    leaf.bezierCurveTo(16.1, 4.6, 14.5, 6.4, 12.2, 6.6);
    leaf.closePath();

    ctx.fillStyle = INK;
    ctx.fill(body);
    // 咬口：镂空（等价于 Flutter PathOperation.difference，且不依赖底板颜色）
    ctx.globalCompositeOperation = 'destination-out';
    ctx.fill(bite);
    ctx.globalCompositeOperation = 'source-over';
    ctx.fill(leaf);
  }

  /**
   * 追加一个独立椭圆子路径。
   * Canvas 的 ellipse() 会从当前点连一条直线到椭圆起点，同一路径里连续追加多个形状时
   * 会在它们之间产生填充细条（例如喙到脚之间的橙色条），必须先 moveTo 到椭圆起点。
   */
  private static addEllipse(path: Path2D, cx: number, cy: number, rx: number, ry: number): void {
    path.moveTo(cx + rx, cy);
    path.ellipse(cx, cy, rx, ry, 0, 0, Math.PI * 2);
    path.closePath();
  }

  /** Linux：企鹅（黑色身体 + 镂空腹部与眼白 + 橙色喙与脚） */
  private drawLinux(ctx: CanvasRenderingContext2D): void {
    const body = new Path2D();
    // 头
    ServerPlatformIcon.addEllipse(body, 12, 6.0, 3.8, 3.8);
    // 身体：上窄下宽的蛋形
    body.moveTo(12, 8.4);
    body.bezierCurveTo(16.0, 8.4, 19.0, 12.0, 19.0, 16.4);
    body.bezierCurveTo(19.0, 20.2, 16.0, 21.8, 12, 21.8);
    body.bezierCurveTo(8.0, 21.8, 5.0, 20.2, 5.0, 16.4);
    body.bezierCurveTo(5.0, 12.0, 8.0, 8.4, 12, 8.4);
    body.closePath();

    ctx.fillStyle = INK;
    ctx.fill(body);
    // 翅膀：沿身体两侧下垂的旋转椭圆（单独填充等价于与身体取并集）
    this.fillRotatedOval(ctx, 4.6, 15.0, 1.4, 4.8, 0.28);
    this.fillRotatedOval(ctx, 19.4, 15.0, 1.4, 4.8, 0.28);

    // 腹部与眼白：镂空
    const cutout = new Path2D();
    cutout.moveTo(12, 11.4);
    cutout.bezierCurveTo(14.4, 11.4, 15.8, 14.0, 15.8, 16.6);
    cutout.bezierCurveTo(15.8, 19.4, 14.2, 20.6, 12, 20.6);
    cutout.bezierCurveTo(9.8, 20.6, 8.2, 19.4, 8.2, 16.6);
    cutout.bezierCurveTo(8.2, 14.0, 9.6, 11.4, 12, 11.4);
    cutout.closePath();
    ServerPlatformIcon.addEllipse(cutout, 10.35, 5.9, 0.85, 1.5);
    ServerPlatformIcon.addEllipse(cutout, 13.65, 5.9, 0.85, 1.5);
    ctx.globalCompositeOperation = 'destination-out';
    ctx.fill(cutout);
    ctx.globalCompositeOperation = 'source-over';

    // 瞳孔
    const pupils = new Path2D();
    ServerPlatformIcon.addEllipse(pupils, 10.5, 6.0, 0.6, 0.6);
    ServerPlatformIcon.addEllipse(pupils, 13.5, 6.0, 0.6, 0.6);
    ctx.fill(pupils);

    // 喙与脚
    const accent = new Path2D();
    accent.moveTo(10.9, 7.6);
    accent.lineTo(13.1, 7.6);
    accent.lineTo(12.0, 9.2);
    accent.closePath();
    ServerPlatformIcon.addEllipse(accent, 8.1, 21.6, 2.3, 1.2);
    ServerPlatformIcon.addEllipse(accent, 15.9, 21.6, 2.3, 1.2);
    ctx.fillStyle = TUX_ORANGE;
    ctx.fill(accent);
  }

  private fillRotatedOval(ctx: CanvasRenderingContext2D, cx: number, cy: number, rx: number, ry: number,
    angle: number): void {
    ctx.save();
    ctx.translate(cx, cy);
    ctx.rotate(angle);
    ctx.beginPath();
    ctx.ellipse(0, 0, rx, ry, 0, 0, Math.PI * 2);
    ctx.fill();
    ctx.restore();
  }
}
