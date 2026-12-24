# Agent Note: 独立脚本上下文与通用协议编解码

Status: implemented

Related: [宿主工具](2026-12-20-js-plugin-host-raw-http-util-and-source-type.md)

## Problem

每次调用重新解析插件脚本；异步等待不一定触发 VM 中断，语法检查的内存限制也没有应用到实际运行路径。

## Decision

在 rust/sourin_core/src/plugins/mod.rs 调用链中，每次新建独立运行时，限定 24 MiB 和 10 秒预算。script.rs 只缓存当前实例在本进程编译的经典脚本字节码。crypto.rs 复用已有库支持 CBC 和公钥加密，文档见 docs/PLUGINS.md。

## Alternatives considered

共享上下文会保留全局状态；从外部读取字节码无法验证来源。两者均不采用。

## Consequences

每次仍重新注入配置、存储和代理。更新脚本替换实例即失效。字节码占用宿主内存，不计入 JS 堆；互操作测试、冷热执行对照和异步挂起测试覆盖主要行为。
