#!/bin/sh
set -eu

target_dir="${CARGO_TARGET_DIR:-$SRCROOT/../rust/sourin_core/target}"
set --
for arch in ${ARCHS:?Missing Xcode architectures}; do
  case "$PLATFORM_NAME:$arch" in
    iphonesimulator:arm64) rust_target=aarch64-apple-ios-sim ;;
    iphonesimulator:x86_64) rust_target=x86_64-apple-ios ;;
    iphoneos:arm64) rust_target=aarch64-apple-ios ;;
    *) echo "error: Unsupported iOS target $PLATFORM_NAME/$arch" >&2; exit 1 ;;
  esac
  core="${SOURIN_IOS_CORE_DIR:-$target_dir/$rust_target/release}/libsourin_core.dylib"
  if [ ! -f "$core" ]; then
    echo "error: Missing $core. Run cargo build --release --target $rust_target --manifest-path rust/sourin_core/Cargo.toml --lib" >&2
    exit 1
  fi
  lipo "$core" -verify_arch "$arch"
  case "$PLATFORM_NAME" in
    iphoneos) expected_platform=IOS ;;
    iphonesimulator) expected_platform=IOSSIMULATOR ;;
  esac
  platform=$(xcrun vtool -arch "$arch" -show-build "$core" | awk '$1 == "platform" { print $2 }')
  if [ "$platform" != "$expected_platform" ]; then
    echo "error: $core ($arch) targets ${platform:-unknown}, expected $expected_platform for $PLATFORM_NAME" >&2
    exit 1
  fi
  if [ -z "${SOURIN_IOS_CORE_DIR:-}" ] || [ "$#" -eq 0 ]; then
    set -- "$@" "$core"
  fi
done

destination="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/libsourin_core.dylib"
mkdir -p "$(dirname "$destination")"
if [ "$#" -eq 1 ]; then
  cp "$1" "$destination"
else
  lipo -create "$@" -output "$destination"
fi
install_name_tool -id '@rpath/libsourin_core.dylib' "$destination"
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ]; then
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$destination"
fi
