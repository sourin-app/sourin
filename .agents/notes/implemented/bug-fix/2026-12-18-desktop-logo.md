# Agent Note: 同步桌面图标与安装资源

Status: implemented

covers: c6feda1

## Problem

Independent: 桌面包、托盘和安装程序采用不同版本的图标，升级后快捷方式仍可能显示旧图标。

## Decision

以原始 PNG 生成带透明圆角的多分辨率 ICO 和留边的 macOS 图标。安装后通知系统刷新图标，手机和电视保留原图与应用显示名。

## Alternatives considered

直接覆盖底图会改变移动端图标并影响重新生成。

## Consequences

图标一致性及多尺寸透明边界测试 5 项通过。
