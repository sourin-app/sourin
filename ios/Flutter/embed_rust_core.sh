#!/bin/sh
set -eu

case "$PLATFORM_NAME" in
  iphonesimulator) rust_target=aarch64-apple-ios-sim ;;
  iphoneos) rust_target=aarch64-apple-ios ;;
  *) echo "error: Unsupported iOS platform $PLATFORM_NAME" >&2; exit 1 ;;
esac

target_dir="${CARGO_TARGET_DIR:-$SRCROOT/../rust/sourin_core/target}"
core_dir="${SOURIN_IOS_CORE_DIR:-$target_dir/$rust_target/release}"
core="$core_dir/libsourin_core.dylib"
if [ ! -f "$core" ]; then
  echo "error: Missing $core. Run cargo build --release --target $rust_target --manifest-path rust/sourin_core/Cargo.toml --lib" >&2
  exit 1
fi

destination="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/libsourin_core.dylib"
mkdir -p "$(dirname "$destination")"
cp "$core" "$destination"
install_name_tool -id '@rpath/libsourin_core.dylib' "$destination"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$destination"
