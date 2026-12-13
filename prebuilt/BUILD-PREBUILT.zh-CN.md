# iOS 与 Desktop 源码编译及版本归档

本文针对本仓库当前版本 **0.106.1**。不包含 Android。
Desktop 默认指 Signal Desktop 使用的 Node/Electron 原生桥接库；不是 C FFI 静态库，也不是 Signal Desktop 应用安装包。

## macOS 一键脚本

根目录提供 `build-prebuilt-macos.sh`，依赖准备和各步骤用途已写在脚本注释中：

```sh
./build-prebuilt-macos.sh ios      # 只构建 iOS
./build-prebuilt-macos.sh desktop  # 构建 Intel + M 系列双架构 Desktop 模块
./build-prebuilt-macos.sh all      # 构建两者（默认）
```

脚本自动读取版本号，输出到 `prebuilt/<版本>/`，同版本重跑会更新对应平台的产物。Desktop 脚本同时生成 `darwin-arm64` 和 `darwin-x64`，并在 `desktop/` 保存包含两者的 npm 包。测试仅运行当前 Node 架构，另一架构需在对应运行时验证。无需手动设置下面的变量；下文保留为手动操作参考。脚本不会自动安装系统依赖。

## 产物目录

按「版本 + 平台/架构」保存：

```text
prebuilt/
└── 0.106.1/
    ├── ios/LibSignalFfi.xcframework
    ├── ios/LibSignalFfi.xcframework.zip
    └── desktop/
        ├── darwin-arm64/
        ├── darwin-x64/
        ├── linux-x64/
        └── win32-x64/
```

下面的命令在仓库根目录执行，使用 Bash/zsh。每次打开终端先设置：

```sh
VERSION=$(python3 -c 'import tomllib; print(tomllib.load(open("Cargo.toml", "rb"))["workspace"]["package"]["version"])')
OUT="$PWD/prebuilt/$VERSION"
mkdir -p "$OUT"
git status --short
```

同版本重新构建会更新产物；Git 提交号仅记录在脚本生成的 build-info.txt 中，不参与目录命名。

## 公共依赖

安装 Rust/rustup、Clang/libclang、CMake、Make、protoc、Python 3.11+、Git。
Rust 版本由根目录 `rust-toolchain` 决定（当前为 1.98.1），升级时以文件为准，不要只看 Cargo.toml 中的最低 Rust 版本。
首次构建需要联网下载工具链、Cargo 依赖和相关源码。

macOS 可先安装 Homebrew 依赖（Rust/rustup 另行安装）：

```sh
brew install cmake protobuf python llvm
rustup show
```

若构建提示找不到 libclang，可设置 `LIBCLANG_PATH="$(brew --prefix llvm)/lib"`。
仓库也提供 `bin/mac_setup.sh`，但会安装更多开发工具及 Android targets，本文不要求执行它。

## iOS：真机与模拟器 XCFramework

必须在 macOS 上安装完整 Xcode，选择对应开发目录，并完成首次启动组件安装：

```sh
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -runFirstLaunch
xcodebuild -version
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios

# 隔离本版本的编译中间产物；打包脚本也读取此变量。
export CARGO_TARGET_DIR="$PWD/target/prebuilt/$VERSION"
CARGO_BUILD_TARGET=aarch64-apple-ios swift/build_ffi.sh --release
CARGO_BUILD_TARGET=aarch64-apple-ios-sim swift/build_ffi.sh --release
CARGO_BUILD_TARGET=x86_64-apple-ios swift/build_ffi.sh --release
python3 swift/build_xcframework.py --zip

mkdir -p "$OUT/ios"
cp -R "$CARGO_TARGET_DIR/LibSignalFfi.xcframework" "$OUT/ios/"
cp "$CARGO_TARGET_DIR/LibSignalFfi.xcframework.zip" "$OUT/ios/"
swift package compute-checksum "$OUT/ios/LibSignalFfi.xcframework.zip"
plutil -p "$OUT/ios/LibSignalFfi.xcframework/Info.plist"
```

完整产物包含 arm64 真机，以及 arm64 + x86_64 模拟器；当前脚本设置 iOS 最低版本为 15。只做 Apple Silicon 模拟器开发时，可仅编译 `aarch64-apple-ios-sim`，再运行 `python3 swift/build_xcframework.py --simulator-only --zip`，但此包不能用于真机。

XCFramework 仅包含 Rust 静态库。Swift API 和 C 头文件由同版本仓库的 `Package.swift` 提供；使用时同时依赖 `LibSignalClient` 和 `LibSignalFfi` binary target。源码与二进制必须匹配，否则可能缺少 `signal_ffi_version_X_Y_Z` 符号。不要单独拿这个 XCFramework 当作完整 Swift SDK。

## Desktop：Node / Electron 原生模块

分别在目标平台原生构建最稳妥：macOS、Linux、Windows 各自构建。`--os-name` 只指定输出平台名称，不能替代交叉编译器、SDK 和系统库。Linux 建议使用与部署环境兼容的 Debian 系统，以免 glibc 版本不兼容。Windows 需安装 Visual Studio C++ Build Tools、Windows SDK 和上述公共依赖，可在开发者终端执行；下面归档命令使用 Bash，可在 Git Bash 中执行，并确保 Python、Node、Rust、MSVC 都可用。

安装兼容仓库依赖的 Node.js/npm；若根目录有 `.nvmrc` 可用 `nvm use` 选择版本。以下构建默认使用当前 Node 的架构，因此 Apple Silicon Mac 默认产出 darwin-arm64。

在根目录设置过 VERSION、OUT 后执行：

```sh
(
  cd node
  npm ci
  npm run build -- --configuration Release --copy-to-prebuilds
  npm run tsc
  npm test
  npm pack --pack-destination "$OUT"
)

PLATFORM=$(node -p 'process.platform + "-" + process.arch')
mkdir -p "$OUT/desktop/$PLATFORM"
cp -R "node/prebuilds/$PLATFORM" "$OUT/desktop/$PLATFORM/prebuilds"
# npm pack 包含 JS、类型声明和原生模块，比只分发 .node 更适合应用集成。
mv "$OUT/signalapp-libsignal-client-$VERSION.tgz" "$OUT/desktop/$PLATFORM/"
```

原生文件为 `node/prebuilds/<平台>-<架构>/@signalapp+libsignal-client.node`。
例如 `darwin-arm64`、`darwin-x64`、`linux-x64`、`linux-arm64`、`win32-x64`、`win32-arm64`。上游将 Linux/Windows arm64 标为实验性。打包前检查 `node/prebuilds/`，避免把历史构建混入 npm 包。

macOS 上需要额外构建 Intel 版本时，可显式执行（完成后按 darwin-x64 单独归档、打包）：

```sh
rustup target add x86_64-apple-darwin
(cd node && npm run build -- --configuration Release --cargo-target x86_64-apple-darwin --node-arch x64 --copy-to-prebuilds)
```

该模块通过 Node-API 提供绑定；最终仍需在实际 Electron 应用与目标机器上验证加载和调用。不能将 `.node` 文件替代 iOS 的 `.a`/XCFramework。

## 升级与可追溯性

升级源码后，重新读取 VERSION 并分别编译各个平台。Swift 源码、C 头文件、Node JS/类型声明和原生二进制应来自同一版本提交。
在每个产物目录旁保留构建记录：Git commit、工作区是否干净、构建命令、Rust/Node/Xcode/操作系统版本，以及文件 SHA-256。即使版本号相同，不同提交或工具链也可能生成不同二进制。

macOS/Linux 例如：

```sh
rustc --version
node --version
# 对具体发布文件执行；macOS 使用 shasum，Linux 也可用 sha256sum。
shasum -a 256 "$OUT/ios/LibSignalFfi.xcframework.zip"
```

本文命令依据 `swift/build_ffi.sh`、`swift/build_xcframework.py`、`node/build_node_bridge.py` 与当前 README 编写；本次仅整理说明，没有实际执行跨平台编译。
