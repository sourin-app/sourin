# Agent Note: 直播全屏沿用已出画面的线路

Status: implemented

covers: 3f137b5

## Problem

Independent: 预览切换到可用线路后，全屏重新从第一条失效地址开始。

## Decision

通过会话快照传递当前地址、线路名和失败地址。先匹配有效地址，再选唯一同名线路。首帧前按候选顺延，手动重试清空本轮失败状态并重新取址。全屏检测限定播放器状态。

## Alternatives considered

长期缓存失败列表会导致已恢复的线路一直被跳过。

## Consequences

直播预览与全屏组件 97 项、原生播放器和浮层入口 39 项通过，三线故障交互另行实测。
