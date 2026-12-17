# Agent Note: 搜索焦点与输入法提交范围

Status: implemented

covers: 9aae4ba 274535d bc73def

## Problem

Independent: 保活页签隐藏后还可请求焦点，移动端返回设置时键盘再次出现。桌面输入法回退通道未接入。

## Decision

切换时释放焦点并隔离隐藏页，桌面进入搜索再请求焦点。Windows 回退仅对活动可编辑控件提交一次。窄屏在输入框下展示可滚动的源筛选条。保留电视方向键和桌面插件的平台边界。

## Alternatives considered

销毁搜索页会丢失结果，触屏自动聚焦会无故唤起键盘。

## Consequences

焦点、输入法、筛选与保活回归 61 项通过，Windows 实机待验。
