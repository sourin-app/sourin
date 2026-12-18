# Agent Note: 固定 Android Release 发布签名配置与 CI Secrets 接入

Status: implemented

## Problem

Independent: `android/app/build.gradle` 的 `release` buildType 原先硬编码 `signingConfig = signingConfigs.debug`，导致不同机器或 GitHub Actions runner 每次构建都会使用各自随机生成的 `debug.keystore`，Android 设备无法直接覆盖安装升级。

## Decision

1. 在 `android/app/build.gradle` 增加 `signingConfigs.release`，优先读取环境变量（`ANDROID_KEYSTORE_PATH` / `ANDROID_KEYSTORE_PASSWORD` / `ANDROID_KEY_ALIAS` / `ANDROID_KEY_PASSWORD` / `ANDROID_KEYSTORE_TYPE`），次选读取被 `.gitignore` 忽略的 `android/key.properties`；存在正式签名配置时启用 `signingConfigs.release`，未配置时普通本地开发构建保留 `signingConfigs.debug` 回退，并支持 `SOURIN_REQUIRE_RELEASE_SIGNING=true` 硬门禁防静默回退。文件继续保持纯 ASCII 以兼容 Windows Gradle 默认编码。
2. 在 `.github/workflows/build.yml` 的 Android 构建步骤最小权限注入 `ANDROID_KEYSTORE_BASE64` 等 Secrets（仅该步骤可见），解码至 `$RUNNER_TEMP/sourin-release.jks` 并在步骤退出时通过 `trap` 清理，开启 `SOURIN_REQUIRE_RELEASE_SIGNING=true`；同时在 APK 核验步骤补充 `apksigner verify --print-certs` 校验且禁止正式签名包使用 `Android Debug` 证书。
3. 本机生成 4096 位 RSA PKCS12 正式发布证书（alias `sourin-release`，30 年有效期，SHA-256 `42:44:26:F8:8C:44:DB:A4:84:F4:5C:AC:C6:16:93:54:FD:3A:6B:16:B1:9D:CC:35:23:46:0F:8D:BE:88:AC:1F`），私钥存放于本机受保护路径并在 `android/key.properties` 引用（均不入库），并已同步写入仓库 GitHub Actions Secrets。

## Alternatives considered

将 keystore 直接提交到仓库会导致私钥公开泄露；依赖开发者每次手动离线 `apksigner` 签名会在 CI 构建或本地迭代中遗漏导致签名不一致。通过忽略的 `android/key.properties` + 环境变量 + GitHub Secrets 可兼顾密钥安全与本地/CI 同签覆盖安装。

## Consequences

本地与 CI 构建的 Android Release APK 将统一使用同一正式发布证书（SHA-256 `42:44:26:F8:…:88:AC:1F`），后续所有版本均可直接覆盖安装；首次从旧 debug 或 rc7/rc8 测试证书升级需卸载旧包一次。
