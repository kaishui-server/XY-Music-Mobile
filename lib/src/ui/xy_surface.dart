import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'xy_theme.dart';
import 'xy_video_wallpaper.dart';
import '../core/settings.dart' show BackgroundFitMode;

/// 深色主题下整屏列表类页面（设置、账号）的半透明底色。
///
/// 主题里 `scaffoldBackgroundColor` 是透明的，页面直接露出应用背景层的
/// 纯黑底（[XyColors.darkBackground]），整屏看是乌黑一块；设置项卡片以
/// 「从该行展开成整页」的方式进入下一级时，过程中就是一片黑色，观感很硬。
/// 铺一层半透明 surface 后，背景层的渐变/自定义壁纸能透出来，展开动画
/// 过渡到下一级也不会变成纯黑。
///
/// 浅色主题返回 null（保持原本的完全透明），不影响壁纸透出。
Color? xyTranslucentPageColor(BuildContext context) {
  if (Theme.of(context).brightness != Brightness.dark) return null;
  return Theme.of(context).colorScheme.surface.withValues(alpha: 0.55);
}

/// 设置 / 账号页「类目卡片」的底色：仅自定义背景（图片/视频壁纸）时返回
/// 半透明色让壁纸透上来；默认主题返回 null，调用方回退到不透明 surface。
///
/// 用户诉求（2026-11-15）：默认主题下纯色背景与半透明卡底色差极小，卡片
/// 改回不透明；自定义背景下保留半透明——浅色主题 alpha 压得太低会和页面
/// 底糊成一片、文字对比度也掉，因此取比深色略高的不透明度（0.72），既能
/// 透出壁纸又保住卡片的边界与可读性。
///
/// 自定义背景判定走 [XyBackgroundScope]（应用根 [XyAppBackground] 注入，
/// imagePath 非空即存在自定义壁纸）。
Color? xyTranslucentCardColor(BuildContext context) {
  final hasCustomBackground =
      XyBackgroundScope.maybeOf(context)?.path.trim().isNotEmpty ?? false;
  if (!hasCustomBackground) return null;
  final dark = Theme.of(context).brightness == Brightness.dark;
  return Theme.of(
    context,
  ).colorScheme.surfaceContainerLow.withValues(alpha: dark ? 0.55 : 0.72);
}

class XyPageBackground extends StatelessWidget {
  const XyPageBackground({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        gradient: dark
            ? const RadialGradient(
                center: Alignment(1.15, -1.0),
                radius: 1.05,
                colors: [Color(0x2EEC4141), Color(0x001F1F1F)],
                stops: [0, 0.7],
              )
            : const RadialGradient(
                center: Alignment(1.1, -1.0),
                radius: 1.05,
                colors: [Color(0x16EC4141), Color(0x00F5F5F5)],
                stops: [0, 0.7],
              ),
      ),
      child: child,
    );
  }
}

/// Shares the app-level decoded wallpaper with descendants such as the drawer.
/// Keeping a single decoded frame avoids a white placeholder flash each time a
/// new XyAppBackground instance (for example, the sidebar) is opened.
class XyBackgroundScope extends InheritedWidget {
  const XyBackgroundScope({
    super.key,
    required this.path,
    required this.image,
    required this.layer,
    required super.child,
  });

  final String path;
  final ui.Image? image;
  final Widget layer;

  static XyBackgroundScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<XyBackgroundScope>();

  @override
  bool updateShouldNotify(XyBackgroundScope oldWidget) =>
      path != oldWidget.path ||
      !identical(image, oldWidget.image) ||
      !identical(layer, oldWidget.layer);
}

/// 跟随页面卡片一起移动或裁剪的主题背景。
class XyRouteBackground extends StatelessWidget {
  const XyRouteBackground({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final layer = XyBackgroundScope.maybeOf(context)?.layer;
    return Stack(
      fit: StackFit.expand,
      children: [
        layer ?? ColoredBox(color: Theme.of(context).colorScheme.surface),
        child,
      ],
    );
  }
}

/// 应用级背景。用户选择的图片只保存在本机应用目录，不会上传到服务器。
class XyAppBackground extends StatefulWidget {
  const XyAppBackground({
    super.key,
    required this.child,
    this.imagePath = '',
    this.blur = 18,
    this.fade = 0,
    this.fit = BackgroundFitMode.cover,
    this.decodedImage,
  });

  final Widget child;
  final String imagePath;
  final double blur;

  /// 壁纸铺放方式：图片与视频动态背景共用（居中裁剪 / 完全铺满）。
  final BackgroundFitMode fit;

  /// 背景淡化强度（0~1）：叠加在基础蒙层之上，深色模式加深黑色蒙层、
  /// 浅色模式加深白色蒙层，数值越高壁纸越暗/越白。
  final double fade;
  final ui.Image? decodedImage;

  @override
  State<XyAppBackground> createState() => _XyAppBackgroundState();
}

class _XyAppBackgroundState extends State<XyAppBackground> {
  Widget? _backgroundLayer;
  String? _layerPath;
  double? _layerBlur;
  double? _layerFade;
  BackgroundFitMode? _layerFit;
  ui.Image? _layerImage;
  Brightness? _layerBrightness;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ensureBackgroundLayer();
  }

  @override
  void didUpdateWidget(XyAppBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    _ensureBackgroundLayer();
  }

  void _ensureBackgroundLayer() {
    final brightness = Theme.of(context).brightness;
    final path = widget.imagePath.trim();
    final blur = widget.blur.clamp(0, 40).toDouble();
    final fade = widget.fade.clamp(0.0, 1.0).toDouble();
    final inherited = XyBackgroundScope.maybeOf(context);
    final decodedImage =
        widget.decodedImage ??
        (inherited?.path.trim() == path ? inherited?.image : null);
    if (_backgroundLayer != null &&
        _layerPath == path &&
        _layerBlur == blur &&
        _layerFade == fade &&
        _layerFit == widget.fit &&
        identical(_layerImage, decodedImage) &&
        _layerBrightness == brightness) {
      return;
    }
    _layerPath = path;
    _layerBlur = blur;
    _layerFade = fade;
    _layerFit = widget.fit;
    _layerImage = decodedImage;
    _layerBrightness = brightness;
    _backgroundLayer = _buildBackgroundLayer(
      path: path,
      blur: blur,
      fade: fade,
      fit: widget.fit,
      decodedImage: decodedImage,
      brightness: brightness,
    );
  }

  Widget _buildBackgroundLayer({
    required String path,
    required double blur,
    required double fade,
    required BackgroundFitMode fit,
    required ui.Image? decodedImage,
    required Brightness brightness,
  }) {
    final dark = brightness == Brightness.dark;
    final hasImage = path.isNotEmpty;
    // 动态壁纸：自定义壁纸既可以是图片也可以是视频（mp4/mov/webm…）。
    // 视频层与原图片层同构——一份清晰打底 + 一份高斯模糊叠层，两层
    // 共享同一个 VideoPlayerController（见 XyVideoWallpaper 的租约池），
    // 渲染成本只是一次纹理采样，不会额外解码一份视频。
    final isVideo = xyIsVideoWallpaperPath(path);
    // 显示方式：居中裁剪（等比铺满后裁切）/ 完全铺满（拉伸铺满）。
    final boxFit = fit == BackgroundFitMode.fill
        ? BoxFit.fill
        : BoxFit.cover;

    Widget image() {
      if (decodedImage != null) {
        return RawImage(
          image: decodedImage,
          fit: boxFit,
          filterQuality: FilterQuality.low,
        );
      }
      return Image.file(
        File(path),
        fit: boxFit,
        cacheWidth: 1440,
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
        errorBuilder: (context, error, stackTrace) => const SizedBox.shrink(),
      );
    }

    Widget media() {
      if (isVideo) return XyVideoWallpaper(path: path, fit: boxFit);
      return image();
    }

    // 整个背景是独立的重绘边界，并且这个 Widget 实例只会在背景设置真的
    // 变化时重建。路由入场、退场和页面滚动只重绘前景，不再让手机 GPU
    // 重新合成模糊图片，避免先出现默认底色再闪出背景图。
    return RepaintBoundary(
      child: ColoredBox(
        color: dark ? XyColors.darkBackground : XyColors.lightBackground,
        child: hasImage
            ? Stack(
                fit: StackFit.expand,
                children: [
                  media(),
                  if (isVideo && blur <= 0)
                    const SizedBox.shrink()
                  else
                    ImageFiltered(
                      imageFilter: ui.ImageFilter.blur(
                        sigmaX: blur,
                        sigmaY: blur,
                      ),
                      child: media(),
                    ),
                  ColoredBox(
                    color: (dark ? Colors.black : Colors.white).withValues(
                      alpha: ((dark ? .38 : .28) + fade).clamp(0.0, 1.0),
                    ),
                  ),
                ],
              )
            : const SizedBox.expand(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _ensureBackgroundLayer();
    return Stack(
      fit: StackFit.expand,
      children: [
        _backgroundLayer!,
        XyBackgroundScope(
          path: widget.imagePath.trim(),
          image: _layerImage,
          layer: _backgroundLayer!,
          child: widget.child,
        ),
      ],
    );
  }
}

class XyPanel extends StatelessWidget {
  const XyPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.radius = XyRadii.large,
    this.color,
    this.blurSigma = 0,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final Color? color;

  /// 对面板后方内容进行模糊。配合半透明 [color] 使用可实现玻璃效果。
  final double blurSigma;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final panel = DecoratedBox(
      decoration: BoxDecoration(
        color:
            color ??
            theme.colorScheme.surface.withValues(alpha: dark ? 0.9 : 0.94),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: dark ? XyColors.darkBorder : XyColors.lightBorder,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: dark ? 0.18 : 0.05),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Padding(padding: padding, child: child),
    );
    if (blurSigma <= 0) return panel;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter.grouped(
        filter: ui.ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
        child: panel,
      ),
    );
  }
}

/// 玻璃容器：BackdropFilter 高斯模糊 + 半透明底色。
///
/// 常驻玻璃效果，不做滚动降级（切换会造成闪屏）。使用时确保外层
/// 有局部裁剪（ClipRRect/ClipOval），否则滤镜区域会外溢。
class XyBackdropGlass extends StatelessWidget {
  const XyBackdropGlass({
    super.key,
    required this.child,
    required this.glassColor,
    this.sigma = 16,
    this.borderRadius,
  });

  /// 玻璃底色（较低不透明度，配合模糊透出后方内容）。
  final Color glassColor;

  /// 高斯模糊半径。
  final double sigma;

  /// 圆角裁剪；外层已裁剪时传 null 避免重复 ClipRRect。
  final BorderRadius? borderRadius;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    Widget content = ColoredBox(color: glassColor, child: child);
    if (sigma > 0) {
      // .grouped 构造挂到 app 根部的 BackdropGroup（app.dart）共享
      // 背景图层：普通 BackdropFilter 只能采样“同图层中绘制在自己
      // 之前”的内容，而 XyAppBackground 为性能被 RepaintBoundary
      // 隔离在独立图层，普通构造永远读不到背景（玻璃模糊全部失效）。
      // grouped 从共享图层采样，多个玻璃元素也只重采样一次。
      content = BackdropFilter.grouped(
        filter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
        child: content,
      );
    }
    final radius = borderRadius;
    if (radius != null) {
      content = ClipRRect(borderRadius: radius, child: content);
    }
    return content;
  }
}
