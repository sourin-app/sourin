# Agent Note: 主动刷新下载目录时重新验证写权限

Status: implemented

covers: d51ca5fd7 9fd945ee4 09f49ece7

## Problem

Independent: 移动设备的可写权限随目录选择和授权状态变化，已有缓存不能反映显式刷新时的状态。

## Decision

普通读取共享同一路径的探测，主动刷新单独检查并仅接受最新结果。播放设置与实际下载使用相同的平台判断，iOS 仅提供沙盒支持的操作。

## Alternatives considered

复用在途旧请求可能在权限变更后报告过期结果。每次读取均写盘则增加不必要的文件操作。

## Consequences

下载目录和设置页回归 9 项通过。Android 默认路径不可写时保留原目录。
