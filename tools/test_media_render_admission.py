"""Compile exact CMake-generated lifetime methods against controlled render APIs.

Run from an MSVC x64 developer environment. No windows or player process opens.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
from urllib.parse import unquote, urlparse

parser = argparse.ArgumentParser()
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--cmake', default='cmake')
args = parser.parse_args()
repo = Path(__file__).resolve().parents[1]
out = args.output.resolve()
out.mkdir(parents=True, exist_ok=False)
packages = json.loads((repo / '.dart_tool/package_config.json').read_text())
uri = next(p['rootUri'] for p in packages['packages'] if p['name'] == 'media_kit_video')
parsed = urlparse(uri)
plugin = Path(unquote(parsed.path).lstrip('/')) / 'windows'
assert parsed.scheme == 'file' and plugin.is_dir()
copied = out / 'plugin'
copied.mkdir()
for path in plugin.iterdir():
    if path.is_file() and path.suffix in ('.h', '.cc'):
        shutil.copyfile(path, copied / path.name)
sources = ['video_output.cc', 'video_output_manager.cc', 'media_kit_video_plugin.cc',
           'media_kit_video_plugin_c_api.cc', 'angle_surface_manager.cc', 'utils.cc']
patch = repo / 'windows/cmake/media_kit_video_shutdown.cmake'
(copied / 'CMakeLists.txt').write_text(
    'add_library(media_kit_video_plugin STATIC ' + ' '.join(sources) + ')\n'
    'include("' + patch.as_posix() + '")\n')
(out / 'CMakeLists.txt').write_text(
    'cmake_minimum_required(VERSION 3.20)\n'
    'project(media_admission_witness LANGUAGES CXX)\nadd_subdirectory(plugin)\n')
def run(command, log):
    with (out / log).open('w') as stream:
        result = subprocess.run(command, cwd=out, stdout=stream,
                                stderr=subprocess.STDOUT, timeout=120)
    return result.returncode

configure = run([args.cmake, '-S', str(out), '-B', str(out / 'build'),
                 '-G', 'NMake Makefiles'], 'configure.log')
result = {'configureExit': configure, 'productGuiAcceptance': False}
if configure == 0:
    generated = out / 'build/plugin/sourin_plugin_fixes/media_kit_video'
    source = (generated / 'video_output.cc').read_text()
    header = (generated / 'video_output.h').read_text()
    assert 'std::atomic<bool> destroyed_{false};' in header
    assert 'std::mutex render_admission_mutex_;' in header
    begin = source.index('VideoOutput::~VideoOutput() {')
    end = source.index('void VideoOutput::Render() {', begin)
    (out / 'generated_video_lifetime.inc').write_text(source[begin:end])
    result['generatedSourceSHA256'] = hashlib.sha256(source.encode()).hexdigest()
    result['generatedHeaderSHA256'] = hashlib.sha256(header.encode()).hexdigest()
    result['patchSHA256'] = hashlib.sha256(patch.read_bytes()).hexdigest()
    result['testSHA256'] = hashlib.sha256(
        (repo / 'windows/runner/tests/media_render_admission_test.cpp').read_bytes()
    ).hexdigest()
    build = run(['cl.exe', '/nologo', '/std:c++17', '/EHsc', '/W4', '/WX',
                 '/I' + str(out), '/I' + str(copied),
                 str(repo / 'windows/runner/tests/media_render_admission_test.cpp'),
                 '/Fe:' + str(out / 'render_admission_test.exe')], 'build.log')
    result['buildExit'] = build
    if build == 0:
        result['testExit'] = run([str(out / 'render_admission_test.exe')], 'test.log')
result['passed'] = result.get('testExit') == 0
(out / 'result.json').write_text(json.dumps(result, indent=2))
print(json.dumps(result))
raise SystemExit(0 if result['passed'] else 1)
