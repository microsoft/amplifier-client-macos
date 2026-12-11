"""Reuse one published application wheel for the native Settings resources.

The web client is built by Unified. Native builds only verify and extract that
existing output, and the ordinary desktop staging owner verifies its asset receipt.
"""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('desktop_staging', ROOT / 'scripts/stage-desktop-app.py')
STAGING = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(STAGING)


def selection(path):
    value = json.loads(Path(path).read_text())
    if (set(value) != {'applicationVersion', 'applicationSource', 'clientRevision', 'wheel'}
            or not re.fullmatch(r'\d+\.\d+\.\d+', str(value['applicationVersion']))
            or not all(re.fullmatch('[a-f0-9]{40}', str(value[k]))
                       for k in ('applicationSource', 'clientRevision'))):
        raise ValueError('Select the exact published application and client sources')
    wheel = value['wheel']
    version = value['applicationVersion']
    expected = ('https://github.com/microsoft/amplifier-unified/releases/download/'
                f'v{version}/amplifier_unified-{version}-py3-none-any.whl')
    if (not isinstance(wheel, dict) or set(wheel) != {'url', 'sha256'}
            or wheel['url'] != expected
            or not re.fullmatch('[a-f0-9]{64}', str(wheel['sha256']))):
        raise ValueError('Select the immutable public application wheel and SHA256')
    return value


def prepare(pin, output, *, wheel=None):
    """Create an owned, reusable input directory; never install the wheel."""
    output = Path(output)
    if output.exists() or output.is_symlink():
        raise ValueError('Settings input output already exists')
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='shared-settings-', dir=output.parent) as temporary:
        temporary = Path(temporary)
        if wheel is None:
            wheel = temporary / 'application.whl'
            with urllib.request.urlopen(pin['wheel']['url'], timeout=120) as response, wheel.open('xb') as target:
                shutil.copyfileobj(response, target)
        else:
            wheel = Path(wheel)
        with wheel.open('rb') as source:
            if hashlib.file_digest(source, 'sha256').hexdigest() != pin['wheel']['sha256']:
                raise ValueError('The published application wheel digest differs')
        static = temporary / 'static'
        static.mkdir()
        prefix = 'amplifier_web/static/'
        with zipfile.ZipFile(wheel) as archive:
            names = set()
            for info in archive.infolist():
                if not info.filename.startswith(prefix) or info.is_dir():
                    continue
                name = info.filename[len(prefix):]
                path = PurePosixPath(name)
                if (name in names or path.is_absolute() or '..' in path.parts or '\\' in name
                        or path.as_posix() != name or (info.external_attr >> 16) & 0o170000 == 0o120000):
                    raise ValueError('Invalid or duplicate application static path')
                names.add(name)
                if name not in {'native-settings.html', 'build.json', 'client-component.json'} and not name.startswith('assets/'):
                    continue
                destination = static / name
                destination.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(info) as source, destination.open('xb') as target:
                    shutil.copyfileobj(source, target)
        if not (static / 'client-component.json').is_file():
            raise ValueError('The published client asset receipt is missing')
        _, metadata = STAGING.settings_input(static, pin['clientRevision'])
        static.rename(output)
    return metadata


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--selection', type=Path, default=ROOT / 'shared-settings.source.json')
    parser.add_argument('--wheel', type=Path, help='Reuse an already acquired exact public wheel')
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    metadata = prepare(selection(args.selection), args.output, wheel=args.wheel)
    print(json.dumps({'directory': str(args.output.resolve()), **metadata}, sort_keys=True))


if __name__ == '__main__':
    main()
