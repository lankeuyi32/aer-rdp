# Aer RDP

Aer RDP 是面向 Android 和 iPad 的远程桌面客户端，支持保存连接、快速连接、触控操作、组合键和远程音频。Flutter 负责界面，Rust 负责 RDP 会话和解码。

## 0.3.0

添加或编辑设备时，在「显示与画质」中选择「自动适配」。连接时会从设备物理分辨率扣除底部安全区和一排或两排快捷栏，再将剩余宽高分别乘以设定倍率。可以点选 1×、1.5×、2×、3×，也可以输入 0.5～3 之间的小数。保存前可查看预计桌面尺寸。

例如，横屏 1920 × 1080 的设备，若快捷栏和底部安全区共占 108 个物理像素，1× 为 1920 × 972，2× 为 3840 × 1944，3× 为 5760 × 2916。2× 会让像素总数变成 4 倍。高倍率下如果画面卡顿，请降低倍率或帧率。

自动适配按连接时的窗口和方向计算，每边最多 8192 像素，尺寸按 4 像素对齐。临时展开键盘或快捷面板不会改变远端分辨率。旋转、分屏或改变快捷栏行数后，重新连接可按新尺寸计算。固定宽高请选择「自定义分辨率」。

新增设备和快速连接默认使用字符直输、1× 和等比显示。旧设备保留原输入方式和拉伸选项，自动分辨率不再受画质预设的短边限制。

### 快捷栏模板

打开「快捷键编辑 → 模板」，单排和双排都可选择「常用」「办公」「终端」。模板只替换常驻底栏，展开面板保持原样。可以继续拖动或编辑按键，点「保存」生效，点「取消」保留上次保存的布局。

### 操作有延迟时

在「编辑远程设备 → 显示与画质 → 自动适配」中点「流畅」，保存并重新连接。它会按当前屏幕和快捷栏计算一个 0.5× 到 1× 的倍率，目标约为 1600 × 900 的像素量。保存的是建议倍率，换设备或改了快捷栏行数后可重新点选。

以上面的横屏为例，旧版均衡模式请求 1600 × 900，新版 2× 请求的像素量约为它的 5.2 倍。可在同一网络和远端主机上反复拖动窗口，对比当前倍率与「流畅」。若两者都慢，再检查网络往返延迟和远端主机负载。

## 下载安装

从 [GitHub Releases](https://github.com/lankeuyi32/aer-rdp/releases) 下载对应版本。

| 平台 | 文件 | 使用说明 |
| --- | --- | --- |
| Android 7.0 及以上 | `aer-rdp.apk` | 支持 arm64-v8a 和 x86_64 |
| iPadOS / iOS 15 及以上 | `aer-rdp-ipad.ipa` | 未签名，需要自行签名后侧载，详见 [iPad 构建和验证](docs/ipad-build-and-verify.md) |

早期 APK 使用调试签名。切换正式签名后，系统可能拒绝覆盖安装。卸载会清除应用数据，请先导出连接配置，确认能重新取得密码和密钥。连接配置导出不包含密码，请妥善保管其中的主机和账号信息。

## 开发与测试

`lib/` 是 Flutter 应用，`crates/rdp-core` 实现会话逻辑，`crates/rdp-ffi` 提供 Flutter 桥接，`crates/rdp-test-server` 用于测试。修改依赖时请一起检查 `Cargo.lock` 和 `pubspec.lock`。

使用稳定版 Rust、Flutter、Python 3.12 和 NASM。在仓库根目录运行以下检查。

```bash
cargo test --locked --workspace
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
bash e2e/run_e2e.sh --self-test
bash e2e/run_e2e.sh --dry-run
```

自检和试运行只验证测试工具与用例清单。实际会话测试见 [E2E 指南](e2e/README.md)。主分支和拉取请求使用 [CI 工作流](.github/workflows/ci.yml)。

## Android 构建

使用 Linux x86_64、JDK 17、Android SDK 36、NDK `27.3.13750724`。设置 `ANDROID_HOME` 和 `ANDROID_NDK_HOME`，确保 Flutter 已识别 Android 工具链。

```bash
rustup target add aarch64-linux-android x86_64-linux-android
cargo install cargo-ndk --locked
bash scripts/build-android.sh --debug
```

APK 位于 `build/app/outputs/flutter-apk/`。正式构建运行 `bash scripts/build-android.sh --release`，需要四个环境变量。`ANDROID_KEYSTORE_PATH` 指向仓库外的密钥库绝对路径，另外三个变量见下表。不要把密钥或口令写入仓库。

### GitHub 发布

在仓库 Settings → Environments 创建 `android-release` 环境，只允许 `v*` 标签部署，在该环境配置以下内容。保留同一把正式签名密钥并单独备份，确保后续版本可以覆盖升级。

| 类型 | 名称 | 内容 |
| --- | --- | --- |
| Secret | `ANDROID_KEYSTORE_BASE64` | 密钥库文件的 Base64 编码，代替本地文件路径 |
| Secret | `ANDROID_KEYSTORE_PASSWORD` | 密钥库口令 |
| Secret | `ANDROID_KEY_ALIAS` | 签名条目别名 |
| Secret | `ANDROID_KEY_PASSWORD` | 签名条目口令 |
| Variable | `ANDROID_SIGNING_SHA256` | 正式签名证书的 SHA-256 指纹，允许带冒号 |

可用 `keytool -list -v -keystore "$ANDROID_KEYSTORE_PATH" -alias "$ANDROID_KEY_ALIAS"` 在本机核对证书指纹。不要使用密钥库文件本身的哈希。

先更新 `pubspec.yaml` 的 `X.Y.Z+构建号`，构建号须高于所有其他正式标签。在已合入主分支的提交上推送 `vX.Y.Z` 标签后，[发布工作流](.github/workflows/release.yml) 会核对版本、构建并验证 APK 和 IPA，发布时附带 `SHA256SUMS.txt`。已有 Release 不会被覆盖。手动重试请选择同一版本标签。

## Windows 同步到 Linux 构建机

复制 `.env.local.example` 为 `.env.local`，填写 SSH 配置。选择专用空目录，例如 `~/aer-rdp`。在 PowerShell 中执行 `./scripts/sync-to-builder.ps1`。

- 同步使用 Git 已跟踪文件的当前工作区内容。新文件需要先 `git add`。密钥、环境配置和安装包会被排除。
- 首次接管已有 Aer RDP 目录时，请先确认没有需要保留的同名改动，再运行 `./scripts/sync-to-builder.ps1 -AdoptExisting`。更稳妥的做法是使用新空目录。
- 后续同步通过 `.aer-rdp-sync.sha256` 核对内容。发现远端改动时会中止，请先核对差异。清理仅涉及上次同步后未被修改、且本次已移除的受管文件。
- 本机可用 `pwsh -NoProfile -File scripts/test-sync-archive.ps1` 和 `bash scripts/test-builder-sync.sh` 验证打包和目录保护。两项检查只使用临时目录。
