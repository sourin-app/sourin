#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
: "${SOURIN_VERSION:?Missing release tag}" "${BUILD_NAME:?Missing version}" "${BUILD_NUMBER:?Missing build number}"
[[ "$SOURIN_VERSION" =~ ^v[0-9]+[.][0-9]+[.][0-9]+-rc[0-9]+$ ]]
[[ "$SOURIN_VERSION" == "v$BUILD_NAME-rc"* && "$BUILD_NUMBER" =~ ^[0-9]+$ ]]

export IPHONEOS_DEPLOYMENT_TARGET=15.0
export CARGO_TARGET_DIR="$PWD/rust/sourin_core/target"
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$PWD=/build/sourin --remap-path-prefix=$HOME=/build"
cargo build --locked --release --target aarch64-apple-ios \
  --manifest-path rust/sourin_core/Cargo.toml --lib
flutter pub get
flutter build ios --release --no-codesign --no-pub --target lib/shell.dart \
  --build-name="$BUILD_NAME" --build-number="$BUILD_NUMBER" \
  --dart-define="SOURIN_VERSION=$SOURIN_VERSION"

out="$PWD/build/rel-ios"
mkdir -p "$out"
ipa="$out/sourin-ios-arm64-${SOURIN_VERSION}-unsigned.ipa"
stage=$(mktemp -d "$PWD/build/ios/rc.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
ditto --norsrc --noextattr build/ios/iphoneos/Runner.app "$stage/Payload/Runner.app"
cd "$stage"
app=Payload/Runner.app
if [[ -e "$app/embedded.mobileprovision" ]] || codesign -d "$app" 2>/dev/null; then
  echo 'Expected an unsigned Runner.app without a provisioning profile' >&2
  exit 1
fi

ruby <<'RUBY'
require 'open3'
def read(*args)
  output, err, status = Open3.capture3(*args, binmode: true)
  abort "#{args.join(' ')}: #{err}" unless status.success?
  output
end

root = 'Payload/Runner.app'
frameworks = "#{root}/Frameworks"
{
  'CFBundleVersion' => ENV.fetch('BUILD_NUMBER'),
  'CFBundleShortVersionString' => ENV.fetch('BUILD_NAME'),
  'DTPlatformName' => 'iphoneos',
  'MinimumOSVersion' => '15.0'
}.each do |key, expected|
  actual = read('plutil', '-extract', key, 'raw', '-o', '-', "#{root}/Info.plist").strip
  abort "#{key}: expected #{expected}, got #{actual}" unless actual == expected
end

core = "#{frameworks}/libsourin_core.dylib"
abort 'Invalid Rust install name' unless read('otool', '-D', core).lines.last.strip == '@rpath/libsourin_core.dylib'
abort 'Missing Rust exports' unless read('nm', '-gU', core).lines.count { |l| l.include?(' _sourin_') } >= 9
abort 'Missing version in Dart AOT' unless File.binread("#{frameworks}/App.framework/App").include?(ENV.fetch('SOURIN_VERSION'))
abort 'Missing media engine' unless File.executable?("#{frameworks}/Mpv.framework/Mpv")
bins = ["#{root}/Runner"] + Dir.glob("#{frameworks}/*.dylib")
Dir.glob("#{frameworks}/*.framework").each do |dir|
  bins << "#{dir}/#{File.basename(dir, '.framework')}"
end
bins.each do |path|
  abort "Unexpected architecture: #{path}" unless read('lipo', '-archs', path).strip == 'arm64'
  info = read('xcrun', 'vtool', '-show-build', path)
  abort "Not a device binary: #{path}" unless info.lines.map(&:strip).include?('platform IOS') || info.include?('LC_VERSION_MIN_IPHONEOS')
  read('otool', '-L', path).lines.drop(1).each do |line|
    dep = line.strip.split.first
    next if dep.start_with?('/System/Library/', '/usr/lib/', '@rpath/libswift')
    target = dep.sub('@rpath/', "#{frameworks}/").sub('@loader_path/', "#{File.dirname(path)}/").sub('@executable_path/', "#{root}/")
    abort "Unresolved dependency: #{path} -> #{dep}" unless target.start_with?("#{root}/") && File.file?(target)
  end
end
puts "Verified #{bins.length} arm64 iOS binaries"
RUBY

zip -qry -X release.ipa Payload
unzip -tq release.ipa
mv release.ipa "$ipa"
shasum -a 256 "$ipa"
