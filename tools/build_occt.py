#!/usr/bin/env python3
"""Build pinned, headless OCCT + the C bridge for Apple's arm64 platforms."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import sys
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
OCCT_URL = 'https://github.com/Open-Cascade-SAS/OCCT/archive/refs/tags/V7_9_2.tar.gz'
OCCT_SHA = '3cd080d3fc33ba0c6c157e110afe3e015859524c4694dbb09812ec9d61595639'
CMAKE_URL = 'https://github.com/Kitware/CMake/releases/download/v3.31.8/cmake-3.31.8-macos-universal.tar.gz'
CMAKE_SHA = 'd1449f969c54d5c00886d5b643340d493dfb3c81cb39ee29b35453395c11ebf7'
PLATFORMS = {'macos': ('macosx', 'arm64-apple-macos15.0', '15.0'),
             'ios': ('iphoneos', 'arm64-apple-ios18.0', '18.0'),
             'simulator': ('iphonesimulator', 'arm64-apple-ios18.0-simulator', '18.0')}


def run(args, **kwargs):
    subprocess.run([str(a) for a in args], check=True, **kwargs)


def archive(url, checksum, path, destination):
    if not path.exists():
        temporary = None
        try:
            with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as output:
                temporary = Path(output.name)
                with urllib.request.urlopen(url, timeout=120) as response:
                    shutil.copyfileobj(response, output)
            if hashlib.sha256(temporary.read_bytes()).hexdigest() != checksum:
                raise RuntimeError(f'Archive checksum mismatch: {path}')
            temporary.replace(path)
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)
    if hashlib.sha256(path.read_bytes()).hexdigest() != checksum:
        raise RuntimeError(f'Archive checksum mismatch: {path}')
    with tarfile.open(path) as contents:
        # These fixed, verified official archives have one root directory.
        root = destination / contents.getmembers()[0].name.split('/')[0]
        if not root.exists():
            with tempfile.TemporaryDirectory(dir=destination) as staging:
                contents.extractall(staging, filter='data')
                (Path(staging) / root.name).replace(root)
    return root


def main():
    if sys.version_info < (3, 12):
        raise SystemExit('OCCT bootstrap requires Python 3.12 or newer (safe tar extraction).')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--platform', choices=['all', *PLATFORMS], default='all')
    parser.add_argument('--cache', type=Path, default=ROOT / '.build/occt')
    parser.add_argument('--output', type=Path, default=ROOT / 'SwiftiumKit/Vendor/SwiftiumOCCT.xcframework')
    args = parser.parse_args()
    # An explicit DEVELOPER_DIR wins (another Xcode); the default works when xcode-select points at the Command Line Tools.
    os.environ.setdefault('DEVELOPER_DIR', '/Applications/Xcode.app/Contents/Developer')
    args.cache.mkdir(parents=True, exist_ok=True)
    downloads = args.cache / 'downloads'
    downloads.mkdir(exist_ok=True)
    source = archive(OCCT_URL, OCCT_SHA, downloads / 'occt.tar.gz', args.cache)
    cmake_root = archive(CMAKE_URL, CMAKE_SHA, downloads / 'cmake.tar.gz', args.cache)
    cmake = cmake_root / 'CMake.app/Contents/bin/cmake'
    platforms = PLATFORMS if args.platform == 'all' else [args.platform]
    for platform in platforms:
        sdk, target, minimum = PLATFORMS[platform]
        sdk_path = subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip()
        build = args.cache / f'build-{platform}'
        output = args.cache / f'output-{platform}'
        output.mkdir(exist_ok=True)
        settings = [f'-DCMAKE_OSX_SYSROOT={sdk_path}', '-DCMAKE_OSX_ARCHITECTURES=arm64',
                    f'-DCMAKE_OSX_DEPLOYMENT_TARGET={minimum}', '-DCMAKE_BUILD_TYPE=Release',
                    '-DBUILD_LIBRARY_TYPE=Static', '-DBUILD_ADDITIONAL_TOOLKITS=TKDESTEP;TKMesh',
                    '-DBUILD_USE_PCH=OFF', '-DUSE_FREETYPE=OFF', '-DUSE_TK=OFF',
                    '-DUSE_XLIB=OFF', '-DUSE_TBB=OFF', '-DUSE_OPENGL=OFF',
                    '-DCMAKE_CXX_FLAGS=-fvisibility=hidden -fvisibility-inlines-hidden',
                    '-DCMAKE_C_FLAGS=-fvisibility=hidden']
        if platform != 'macos':
            settings.append('-DCMAKE_SYSTEM_NAME=iOS')
        for module in ['FoundationClasses', 'ModelingData', 'ModelingAlgorithms', 'Visualization',
                       'ApplicationFramework', 'DataExchange', 'DETools', 'Draw']:
            settings.append(f'-DBUILD_MODULE_{module}=OFF')
        run([cmake, '-S', source, '-B', build, *settings])
        run([cmake, '--build', build, '--parallel', '4'])
        run(['xcrun', '--sdk', sdk, 'clang++', '-std=c++17', '-O2', '-fvisibility=hidden',
             '-fvisibility-inlines-hidden', '-target', target, '-isysroot', sdk_path,
             '-I', build / 'include/opencascade', '-I', ROOT / 'tools/occt/include', '-c',
             ROOT / 'tools/occt/Bridge.cpp', '-o', output / 'Bridge.o'])
        libraries = sorted(build.rglob('libTK*.a'))
        if not libraries:
            raise RuntimeError('OCCT produced no static libraries')
        run(['xcrun', 'libtool', '-static', '-o', output / 'libSwiftiumOCCT.a', output / 'Bridge.o', *libraries])
    headers = args.cache / 'headers'
    headers.mkdir(exist_ok=True)
    shutil.copy2(ROOT / 'tools/occt/include/SwiftiumOCCT.h', headers)
    (headers / 'module.modulemap').write_text('module SwiftiumOCCT { header "SwiftiumOCCT.h" export * }\n')
    command = ['xcodebuild', '-create-xcframework']
    for platform in PLATFORMS:
        library = args.cache / f'output-{platform}/libSwiftiumOCCT.a'
        if library.exists():
            command += ['-library', library, '-headers', headers]
    temporary = args.cache / 'SwiftiumOCCT.xcframework'
    if temporary.exists():
        shutil.rmtree(temporary)
    run([*command, '-output', temporary])
    install(temporary, args.output)
    print(f'Built {args.output}')


def install(built, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.is_symlink():  # a worktree's link to the main checkout's copy: replace the link, never its target
        destination.unlink()
    elif destination.exists():
        shutil.rmtree(destination)
    shutil.copytree(built, destination)


if __name__ == '__main__':
    main()
