# Agent Note: 横屏安全区与选源详情一致性

Status: implemented

covers: 29152b9 f0876b2 5a84aab 087937c bc6079f f220a30 ae88949 656958a ccdbdc8 7cb4af9 f69f6de 057dc79

## Problem

Independent: 横屏侧边安全区未留白，切源后上一份选集仍可见，预探测和选源重复请求。

## Decision

触屏非全屏横向避让，影院底色跟随主题，历史确认按钮限制单行。按源、作品和线路合并并发请求，切换即清除旧详情。书架保留已看完的作品，追更按单线路计数，下载限定当前线路。

## Alternatives considered

整页固定留白会挤压全屏视频。沿用已失败的请求会阻止后续重试。

## Consequences

首页、详情和书架 47 项及原生横屏组件 1 项通过。
