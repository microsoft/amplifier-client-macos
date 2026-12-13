"""Assemble the one native app layout for archives and the online package.

Compilation, signing and publication stay with their existing owners. This step
copies already-built native inputs and configures the existing Sparkle policy.
"""
import argparse
import hashlib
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


def settings_input(directory, source=None):
    """Reuse canonical web build output; this owner never builds browser source."""
    if not directory:
        raise ValueError('Provide the prepared shared Settings build with AMPLIFIER_SETTINGS_DIRECTORY')
    root = Path(directory)
    entry, build = root / 'native-settings.html', root / 'build.json'
    if not entry.is_file() or not build.is_file() or not (root / 'assets').is_dir():
        raise ValueError('The shared client build must contain native-settings.html, build.json and assets')
    component_path = root / 'client-component.json'
    component = json.loads(component_path.read_text()) if component_path.is_file() else None
    if component is not None:
        selected = component['source']['revision']
        if component['source']['repository'] != 'https://github.com/microsoft/amplifier-client-web':
            raise ValueError('Shared Settings must come from the canonical web client')
        if source is not None and source != selected:
            raise ValueError('The Settings build does not match the selected client source')
        source = selected
    if not isinstance(source, str) or not re.fullmatch('[a-f0-9]{40}', source):
        raise ValueError('Select the exact shared client source for the Settings build')
    identity = json.loads(build.read_text())
    if not isinstance(identity.get('id'), str) or not re.fullmatch('[a-f0-9]{16}', identity['id']):
        raise ValueError('The shared client build identity is missing')
    if component is not None and identity != component['build']:
        raise ValueError('The Settings build identity differs from its canonical receipt')
    paths = [entry, build, *sorted((root / 'assets').rglob('*'))]
    if component is not None: paths.append(component_path)
    files, digest = [], hashlib.sha256()
    for path in paths:
        if path.is_symlink():
            raise ValueError('The Settings build cannot contain linked files')
        if path.is_dir(): continue
        if not path.is_file(): raise ValueError('The Settings build contains a missing asset')
        name = path.relative_to(root).as_posix(); content = path.read_bytes()
        if component is not None and path != component_path:
            recorded = component['assets'].get(name)
            if recorded != {'sha256': hashlib.sha256(content).hexdigest(), 'bytes': len(content)}:
                raise ValueError('The Settings asset differs from its canonical receipt: ' + name)
        digest.update(name.encode() + b'\0' + content)
        files.append((path, name))
    return files, {'sourceRevision': source, 'build': identity, 'sha256': digest.hexdigest()}


def stage(app, *, binaries, framework, source, environment=None, require_updates=False,
          development_architecture=None, settings_directory=None, settings_source=None):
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
    service_helper = binaries / 'AmplifierService'
    resources = binaries / 'AmplifierMac_AmplifierApp.bundle'
    if not executable.is_file() or not service_helper.is_file() or not resources.is_dir() or not framework.is_dir():
        raise ValueError('The native executables, resources and Sparkle framework are required')
    for binary in (executable, service_helper):
        actual_architectures = subprocess.check_output(['lipo', '-archs', str(binary)], text=True).split()
        if sorted(actual_architectures) != sorted(architectures):
            raise ValueError('The native executable does not match the selected architectures')
    settings_files, settings_metadata = settings_input(
        settings_directory or environment.get("AMPLIFIER_SETTINGS_DIRECTORY"),
        settings_source or environment.get("AMPLIFIER_SETTINGS_SOURCE"))
    contents = app / 'Contents'
    (contents / 'MacOS').mkdir(parents=True)
    (contents / 'Resources').mkdir()
    (contents / 'Frameworks').mkdir()
    shutil.copy2(executable, contents / 'MacOS/Amplifier')
    shutil.copy2(ROOT / 'Info.plist', contents / 'Info.plist')
    shutil.copytree(resources, contents / 'Resources' / resources.name, symlinks=True)
    shutil.copytree(framework, contents / 'Frameworks/Sparkle.framework', symlinks=True)
    for path, relative in settings_files:
        destination = contents / 'Resources/Settings' / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, destination)
    subprocess.run(['python3', str(ROOT / 'scripts/package-app-icon.py'), str(app),
                    str(ROOT / 'Assets/Amplifier.icns')], check=True, env=environment)
    subprocess.run(['python3', str(ROOT / 'configure-updates.py'), str(contents / 'Info.plist')],
                   check=True, env=environment)
    info = plistlib.loads((contents / 'Info.plist').read_bytes())
    helper_contents = contents / 'Helpers/Amplifier Service.app/Contents'
    (helper_contents / 'MacOS').mkdir(parents=True)
    (helper_contents / 'Resources').mkdir()
    shutil.copy2(service_helper, helper_contents / 'MacOS/AmplifierService')
    shutil.copy2(ROOT / 'Assets/Amplifier.icns', helper_contents / 'Resources/Amplifier.icns')
    helper_plist = {
        'CFBundleDevelopmentRegion': 'en',
        'CFBundleDisplayName': 'Amplifier',
        'CFBundleExecutable': 'AmplifierService',
        'CFBundleIconFile': 'Amplifier',
        'CFBundleIdentifier': 'com.microsoft.amplifier.service',
        'CFBundleInfoDictionaryVersion': '6.0',
        'CFBundleName': 'Amplifier',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': info['CFBundleShortVersionString'],
        'CFBundleVersion': info['CFBundleVersion'],
        'LSMinimumSystemVersion': info['LSMinimumSystemVersion'],
        'LSUIElement': True,
        'NSDocumentsFolderUsageDescription': 'Amplifier accesses files in your Documents folder when you work on them.',
        'NSDesktopFolderUsageDescription': 'Amplifier accesses files on your Desktop when you work on them.',
        'NSDownloadsFolderUsageDescription': 'Amplifier accesses files in your Downloads folder when you work on them.',
        'NSNetworkVolumesUsageDescription': 'Amplifier accesses files on network volumes when you work on them.',
        'NSAppleEventsUsageDescription': 'Amplifier uses automation when tools you run need to interact with other apps.',
    }
    (helper_contents / 'Info.plist').write_bytes(plistlib.dumps(helper_plist))
    metadata = {
        'product': 'Amplifier for Mac', 'bundleIdentifier': info['CFBundleIdentifier'],
        'version': info['CFBundleShortVersionString'], 'build': info['CFBundleVersion'],
        'sourceRevision': source, 'architectures': architectures,
        'notarizationRequired': environment.get('AMPLIFIER_REQUIRE_NOTARIZATION') == '1',
        'diskImageNotarizationRequired': environment.get('AMPLIFIER_REQUIRE_NOTARIZATION') == '1',
        'updateFeed': environment.get('AMPLIFIER_UPDATE_FEED_URL') or None,
        'sharedSettings': settings_metadata,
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
    parser.add_argument('--settings-directory', type=Path, help='Prepared canonical web dist or verified wheel static directory')
    parser.add_argument('--settings-source', help='Exact client revision for a local development dist without its Unified receipt')
    parser.add_argument('--source', help='Exact verified source revision when staging outside a Git checkout')
    parser.add_argument('--development-architecture', choices=('arm64', 'x86_64'),
                        help='Stage a development app for this architecture; consumer releases remain universal')
    args = parser.parse_args()
    source = args.source if args.source is not None else subprocess.check_output(
        ['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    metadata = stage(args.app, binaries=args.binaries, framework=args.framework, source=source,
                     require_updates=args.require_updates, development_architecture=args.development_architecture,
                     settings_directory=args.settings_directory, settings_source=args.settings_source)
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
