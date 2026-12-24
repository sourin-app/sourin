# Agent Note: 触屏暂停与快进手势分开配置

Status: implemented

covers: c3f3032 48a5f77 2c6c2bb 97d08eb 4334364

## Problem

Independent: 触屏端显示控制栏会同时暂停，且双击暂停错误依赖快进偏好。

## Decision

触屏默认单击切换控制栏，双击中央暂停，左右快进关闭时双击全屏均可暂停。单击暂停可选。双指缩放优先于长按和双击，弹窗期间冻结画面手势。长按结束调用最新回调。

## Alternatives considered

共用一个双击开关会丢失独立暂停操作。

## Consequences

触控设置、持久化、防穿透与原生播放器四种组合共 70 项通过。
