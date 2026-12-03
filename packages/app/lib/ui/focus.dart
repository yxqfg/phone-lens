import 'package:flutter/widgets.dart';

/// 收起软键盘并清掉主焦点。
///
/// 用 `primaryFocus` 而不是 `FocusScope.of(context)`：Home 用 `IndexedStack`
/// 常驻所有 tab，隐藏页里的搜索框仍可能是路由的 focusedChild——按 context
/// 取 scope 不一定能摘掉它，直接清 primaryFocus 才是跨 tab 的根治点。
void dismissKeyboard() {
  FocusManager.instance.primaryFocus?.unfocus();
}

/// 直接传给 `TextField.onTapOutside`。
///
/// Android/iOS 上 Flutter 默认「手指点外部不收焦点」（只对桌面/鼠标生效），
/// 所以每个搜索框都必须显式覆写，否则焦点会一直挂着：之后点开任意弹层，
/// 关闭时路由把焦点还给搜索框，输入法就会「莫名其妙」弹回来。
void unfocusOnTapOutside(PointerDownEvent event) => dismissKeyboard();
