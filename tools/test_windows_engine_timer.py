"""Compile the selected engine's exact TimerThread with real MSVC timed waits.

Run from an MSVC x64 developer environment. No window or application is started.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument('--engine-root', type=Path, required=True)
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--engine-toolchain', action='store_true',
                    help='Use the engine clang-cl, C++20, release optimization and static CRT')
args = parser.parse_args()
out = args.output.resolve()
out.mkdir(parents=True, exist_ok=False)
source = args.engine_root / 'shell/platform/windows/task_runner_window.cc'
header = source.with_suffix('.h')
body = source.read_text(encoding='utf-8')
declarations = header.read_text(encoding='utf-8')
declarations = declarations[
    declarations.index('class TimerThread {'):
    declarations.index('// Hidden HWND responsible')
]
body = body[body.index('TimerThread::TimerThread('):
            body.index('// Timer used for PollOnce timeout.')]
generated = out / 'engine_timer_exact.inc'
generated.write_text('namespace flutter {\n' + declarations + body + '\n}\n',
                     encoding='utf-8')
test = Path(__file__).resolve().parents[1] / 'windows/runner/tests/engine_timer_test.cpp'
result = {
    'source': str(source),
    'sourceSHA256': hashlib.sha256(source.read_bytes()).hexdigest().upper(),
    'headerSHA256': hashlib.sha256(header.read_bytes()).hexdigest().upper(),
    'testSHA256': hashlib.sha256(test.read_bytes()).hexdigest().upper(),
    'extractedSHA256': hashlib.sha256(generated.read_bytes()).hexdigest().upper(),
    'guiStarted': False,
    'productStaleFrameAccepted': False,
}
compiler = (args.engine_root / 'buildtools/windows-x64/clang/bin/clang-cl.exe'
            if args.engine_toolchain else Path('cl.exe'))
flags = (['/std:c++20', '/O1', '/MT', '/DNDEBUG', '/D_HAS_EXCEPTIONS=0']
         if args.engine_toolchain else ['/std:c++17', '/EHsc'])
result['engineToolchain'] = args.engine_toolchain
result['compiler'] = str(compiler)
result['flags'] = flags
if compiler.is_file():
    result['compilerSHA256'] = hashlib.sha256(compiler.read_bytes()).hexdigest().upper()
def run(command, log):
    with (out / log).open('xb') as stream:
        return subprocess.run(command, cwd=out, stdout=stream,
                              stderr=subprocess.STDOUT, timeout=60).returncode

result['buildExit'] = run([
    str(compiler), '/nologo', *flags, '/W4', '/WX',
    '/I' + str(out), str(test), '/Fe:' + str(out / 'engine_timer_test.exe'),
], 'build.log')
if result['buildExit'] == 0:
    result['testExit'] = run([str(out / 'engine_timer_test.exe')], 'test.log')
result['passed'] = result.get('testExit') == 0
(out / 'result.json').write_text(json.dumps(result, indent=2) + '\n', encoding='utf-8')
print(json.dumps(result))
raise SystemExit(0 if result['passed'] else 1)
