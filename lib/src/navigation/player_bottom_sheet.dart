import 'package:flutter/material.dart';

import 'animated_page_route.dart';
import 'predictive_back.dart';

/// 播放详情页里的底部面板沿原有竖向动画跟手返回。
Future<T?> showXyPlayerBottomSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Color? backgroundColor,
  bool useRootNavigator = false,
  bool isScrollControlled = false,
  bool? showDragHandle,
  bool useSafeArea = false,
  ShapeBorder? shape,
}) {
  final caller = ModalRoute.of(context);
  if (!xyPredictiveBackEnabled ||
      !xyPredictiveBackSupported ||
      (caller is! XyPlayerSheetRoute && caller is! _XyPlayerBottomSheetRoute)) {
    return showModalBottomSheet<T>(
      context: context,
      builder: builder,
      backgroundColor: backgroundColor,
      useRootNavigator: useRootNavigator,
      isScrollControlled: isScrollControlled,
      showDragHandle: showDragHandle,
      useSafeArea: useSafeArea,
      shape: shape,
    );
  }
  final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
  final labels = MaterialLocalizations.of(context);
  return navigator.push(
    _XyPlayerBottomSheetRoute<T>(
      builder: builder,
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      barrierLabel: labels.scrimLabel,
      barrierOnTapHint: labels.scrimOnTapHint(labels.bottomSheetLabel),
      modalBarrierColor: Theme.of(context).bottomSheetTheme.modalBarrierColor,
      backgroundColor: backgroundColor,
      isScrollControlled: isScrollControlled,
      showDragHandle: showDragHandle,
      useSafeArea: useSafeArea,
      shape: shape,
    ),
  );
}

class _XyPlayerBottomSheetRoute<T> extends ModalBottomSheetRoute<T> {
  _XyPlayerBottomSheetRoute({
    required super.builder,
    required super.isScrollControlled,
    super.capturedThemes,
    super.barrierLabel,
    super.barrierOnTapHint,
    super.modalBarrierColor,
    super.backgroundColor,
    super.showDragHandle,
    super.useSafeArea,
    super.shape,
  });

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => XyPredictiveBackScope(
    child: super.buildPage(context, animation, secondaryAnimation),
  );
}
