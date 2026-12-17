# Agent Note: 本地分集续播沿用可核实的进度键

Status: implemented

covers: dcff4291b 42d0ae013 b6e9d726f cd18ce04f

## Problem

覆盖安装会改变容器标识，入口以外的分集同样会失去旧进度。

## Decision

延续[线路与历史重开](../testing/2026-11-25-windows-lines-media-and-history-reopen.md)的身份隔离。本地历史保留独立入口、作品名与分集信息。仅对默认目录按作品文件夹和文件名对应旧容器，规范化系统路径别名，播放用当前文件，写进度用原记录键。

## Alternatives considered

按标题或文件名全局匹配会串到其他作品。当前路径优先，多个旧候选时保留各自进度。

## Consequences

本地历史、路径、运行时与构建四组 18 项通过。自选目录不按旧容器猜测。
