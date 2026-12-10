"""Assemble the one native app layout for archives and the online package.

Compilation, signing and publication stay with their existing owners. This step
copies already-built native inputs and configures the existing Sparkle policy.
"""
import argparse
import json
import importlib.util
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def validate_updates(environment, *, required):
    spec = importlib.util.spec_from_file_location('desktop_update_configuration', ROOT / 'configure-updates.py')
    owner = importlib.util.module_from_spec(spec); spec.loader.exec_module(owner)
    result = owner.configuration(environment.get('AMPLIFIER_UPDATE_FEED_URL', ''),
                                 environment.get('AMPLIFIER_UPDATE_PUBLIC_KEY', ''))
    if required and not result:
        raise ValueError('The consumer app requires its existing signed update feed and public key')
    return result


def stage(app, *, binaries, framework, source, environment=None, require_updates=False,
          development_architecture=None):
    app, binaries, framework = Path(app), Path(binaries), Path(framework)
    environment = dict(os.environ if environment is None else environment)
    if development_architecture not in (None, 'arm64', 'x86_64'):
        raise ValueError('Select arm64 or x86_64 for a development app')
    if development_architecture is not None and require_updates:
        raise ValueError('The consumer release requires a universal app')
    architectures = [development_architecture] if development_architecture else ['arm64', 'x86_64']
    validate_updates(environment, required=require_updates)
    if app.exists() or app.is_symlink():
        raise ValueError('App staging already exists; preserve its previous owner')
    if not re.fullmatch('[a-f0-9]{40}', source):
        raise ValueError('Select the exact native source')
    executable = binaries / 'Amplifier'
    resources = binaries / 'AmplifierMac_AmplifierApp.bundle'
    if not executable.is_file() or not resources.is_dir() or not framework.is_dir():
        raise ValueError('The native executable, resources and Sparkle framework are required')
    actual_architectures = subprocess.check_output(['lipo', '-archs', str(executable)], text=True).split()
    if sorted(actual_architectures) != sorted(architectures):
        raise ValueError('The native executable does not match the selected architectures')
    contents = app / 'Contents'
    (contents / 'MacOS').mkdir(parents=True)
    (contents / 'Resources').mkdir()
    (contents / 'Frameworks').mkdir()
    shutil.copy2(executable, contents / 'MacOS/Amplifier')
    shutil.copy2(ROOT / 'Info.plist', contents / 'Info.plist')
    shutil.copytree(resources, contents / 'Resources' / resources.name, symlinks=True)
    shutil.copytree(framework, contents / 'Frameworks/Sparkle.framework', symlinks=True)
    subprocess.run(['python3', str(ROOT / 'scripts/package-app-icon.py'), str(app),
                    str(ROOT / 'Assets/Amplifier.icns')], check=True, env=environment)
    subprocess.run(['python3', str(ROOT / 'configure-updates.py'), str(contents / 'Info.plist')],
                   check=True, env=environment)
    info = plistlib.loads((contents / 'Info.plist').read_bytes())
    metadata = {
        'product': 'Amplifier for Mac', 'bundleIdentifier': info['CFBundleIdentifier'],
        'version': info['CFBundleShortVersionString'], 'build': info['CFBundleVersion'],
        'sourceRevision': source, 'architectures': architectures,
        'notarizationRequired': environment.get('AMPLIFIER_REQUIRE_NOTARIZATION') == '1',
        'diskImageNotarizationRequired': environment.get('AMPLIFIER_REQUIRE_NOTARIZATION') == '1',
        'updateFeed': environment.get('AMPLIFIER_UPDATE_FEED_URL') or None,
    }
    (contents / 'Resources/BUILD-INFO.json').write_text(json.dumps(metadata, indent=2) + '\n')
    return metadata


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--binaries', type=Path, required=True)
    parser.add_argument('--framework', type=Path, required=True)
    parser.add_argument('--metadata-directory', type=Path)
    parser.add_argument('--require-updates', action='store_true')
    parser.add_argument('--source', help='Exact verified source revision when staging outside a Git checkout')
    parser.add_argument('--development-architecture', choices=('arm64', 'x86_64'),
                        help='Stage a development app for this architecture; consumer releases remain universal')
    args = parser.parse_args()
    source = args.source if args.source is not None else subprocess.check_output(
        ['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    metadata = stage(args.app, binaries=args.binaries, framework=args.framework, source=source,
                     require_updates=args.require_updates, development_architecture=args.development_architecture)
    if args.metadata_directory:
        args.metadata_directory.mkdir(parents=True, exist_ok=True)
        (args.metadata_directory / 'BUILD-INFO.json').write_text(json.dumps(metadata, indent=2) + '\n')
        (args.metadata_directory / 'CLIENT-INFO.json').write_text(json.dumps({
            'schema_version': 1, 'product': 'amplifier-client-macos',
            'version': metadata['version'], 'source': source,
            'targets': [{'arm64': 'darwin-aarch64', 'x86_64': 'darwin-x86_64'}[architecture]
                        for architecture in metadata['architectures']],
            'entrypoint': 'Contents/MacOS/Amplifier',
        }, indent=2) + '\n')


if __name__ == '__main__':
    main()
