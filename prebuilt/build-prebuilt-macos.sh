#!/bin/bash
# macOS 本地构建：iOS XCFramework / Intel + M 系列双架构 Desktop Node 模块。
# 用法：./build-prebuilt-macos.sh ios | desktop | all
# 首次准备（只需手动做一次）：
# 1. 安装完整 Xcode，打开一次完成组件安装；提供 Apple SDK 和编译工具。
#    如有多个 Xcode：sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
# 2. 安装 Rust/rustup；仓库 rust-toolchain 会选择所需 Rust 版本。
# 3. brew install cmake protobuf python llvm
#    提供 C/C++ 依赖构建工具、Protocol Buffers 编译器、Python 3.11+ 和 libclang。
# 4. 构建 Desktop 时另外安装 Node.js（含 npm），版本需满足 node/package.json 依赖。
# 首次运行需要联网，下载 Rust targets、Cargo 和 npm 依赖。
set -euo pipefail
cd "$(dirname "$0")"

MODE=${1:-all}
case "$MODE" in
  ios|desktop|all) ;;
  -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
  *) echo "用法：$0 [ios|desktop|all]" >&2; exit 2 ;;
esac
[[ $(uname -s) == Darwin ]] || { echo '此脚本仅支持 macOS。' >&2; exit 1; }

# 第 1 步：检查工具，提前提示缺失依赖。
for tool in git python3 rustup cargo cmake protoc clang; do
  command -v "$tool" >/dev/null || { echo "缺少工具：$tool，请按脚本开头说明安装。" >&2; exit 1; }
done
python3 -c 'import tomllib' || { echo '需要 Python 3.11 或更新版本。' >&2; exit 1; }
if [[ "$MODE" != desktop ]]; then
  xcodebuild -version # 确认已选择完整 Xcode，而非只有 Command Line Tools。
fi
if [[ "$MODE" != ios ]]; then
  command -v node >/dev/null && command -v npm >/dev/null || { echo '请先安装 Node.js/npm。' >&2; exit 1; }
fi
if [[ -z ${LIBCLANG_PATH:-} ]] && command -v brew >/dev/null; then
  LLVM_PREFIX=$(brew --prefix llvm 2>/dev/null || true)
  if [[ -n "$LLVM_PREFIX" && -d "$LLVM_PREFIX/lib" ]]; then
    export LIBCLANG_PATH="$LLVM_PREFIX/lib"
  fi
fi

# 第 2 步：按版本归档；同版本重新运行会更新对应平台产物。
VERSION=$(python3 -c 'import tomllib; print(tomllib.load(open("Cargo.toml", "rb"))["workspace"]["package"]["version"])')
COMMIT=$(git rev-parse HEAD)
OUT="$PWD/prebuilt/$VERSION"
mkdir -p "$OUT"
# 使用独立 Cargo 目录，防止混用其他版本/构建配置的中间产物。
export CARGO_TARGET_DIR="$PWD/target/prebuilt/$VERSION"
# 不继承终端中的其他交叉编译目标；iOS 在下面逐项明确指定。
unset CARGO_BUILD_TARGET

# 第 3 步：保存构建环境和源码状态，方便以后追溯二进制来源。
{
  echo "version=$VERSION"
  echo "commit=$COMMIT"
  echo "mode=$MODE"
  sw_vers
  rustc --version
  cargo --version
  python3 --version
  if [[ "$MODE" != desktop ]]; then xcodebuild -version; fi
  if [[ "$MODE" != ios ]]; then node --version; npm --version; fi
  echo '工作区状态（含未提交修改；本记录不是源码备份）：'
  git status --short
} > "$OUT/build-info.txt"
echo "产物目录：$OUT"

if [[ "$MODE" != desktop ]]; then
  # 第 4 步：安装三个 Rust 目标，分别编译真机 arm64、模拟器 arm64/x86_64。
  rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
  for target in aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios; do
    CARGO_BUILD_TARGET="$target" bash swift/build_ffi.sh --release
  done
  # 第 5 步：把静态库合成 XCFramework，同时生成可分发 ZIP，再归档。
  python3 swift/build_xcframework.py --zip
  mkdir -p "$OUT/ios"
  # 先清除旧框架，避免 cp 把新框架嵌套进旧目录。
  rm -rf "$OUT/ios/LibSignalFfi.xcframework"
  cp -R "$CARGO_TARGET_DIR/LibSignalFfi.xcframework" "$OUT/ios/"
  cp "$CARGO_TARGET_DIR/LibSignalFfi.xcframework.zip" "$OUT/ios/"
  swift package compute-checksum "$OUT/ios/LibSignalFfi.xcframework.zip" > "$OUT/ios/swift-checksum.txt"
fi

if [[ "$MODE" != ios ]]; then
  # 第 6 步：在临时源码副本中构建，避免 npm 安装/打包混入原目录的历史产物。
  # 使用当前工作区源码（包含未提交修改），排除依赖、缓存和历史二进制。
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/libsignal-build.XXXXXX")
  trap 'rm -rf "$WORK"' EXIT
  rsync -a --exclude=.git --exclude=.build --exclude=target --exclude=prebuilt \
    --exclude=node_modules --exclude=prebuilds --exclude=dist --exclude=build ./ "$WORK/"
  # 同时安装 Apple Silicon 和 Intel 的 Rust 标准库，明确指定目标，不受 Node 架构影响。
  rustup target add aarch64-apple-darwin x86_64-apple-darwin
  DEST="$OUT/desktop"
  mkdir -p "$DEST"
  (
    cd "$WORK/node"
    # npm ci 按 lockfile 安装依赖；两个 build 分别编译两种架构。
    npm ci
    # 查找目录必须与 Cargo 实际输出目录一致，否则编译成功后仍会报找不到库。
    npm run build -- --configuration Release --cargo-build-dir "$CARGO_TARGET_DIR" --cargo-target aarch64-apple-darwin --node-arch arm64 --copy-to-prebuilds
    npm run build -- --configuration Release --cargo-build-dir "$CARGO_TARGET_DIR" --cargo-target x86_64-apple-darwin --node-arch x64 --copy-to-prebuilds
    npm run tsc
    # 第 7 步：测试当前 Node 架构；另一架构仍需在对应机器/运行时验证。
    # npm 包同时包含两种架构，应用加载时自动选择匹配的原生模块。
    npm test
    npm pack --pack-destination "$DEST"
    for PLATFORM in darwin-arm64 darwin-x64; do
      mkdir -p "$DEST/$PLATFORM"
      rm -rf "$DEST/$PLATFORM/prebuilds"
      cp -R "prebuilds/$PLATFORM" "$DEST/$PLATFORM/prebuilds"
      file "prebuilds/$PLATFORM/@signalapp+libsignal-client.node"
    done
  )
fi

# 第 8 步：为发布文件生成 SHA-256，用来核对复制/下载后的文件是否一致。
(
  cd "$OUT"
  find . -type f ! -name SHA256SUMS -exec shasum -a 256 {} \; > SHA256SUMS
)
echo "构建完成：$OUT"
echo 'iOS 需搭配同版本 Swift 源码；Desktop 还需在实际 Electron 应用中验证。'
