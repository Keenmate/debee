#!/usr/bin/env python3
"""
Build a debee release: the zip in the layout of a project folder, its .sha256 and debee.json.

    python .github/scripts/package-release.py VERSION OUTDIR [--latest] [--as-version X]

OUTDIR gets the paths updateDebee reads (DEBEEUPDATEURL), the same as GitHub's release URLs:
    OUTDIR/download/vX/debee-X.zip, debee-X.zip.sha256, debee.json
    OUTDIR/latest/download/debee.json        (--latest)
--as-version labels the package with another version (test releases built from this tree).

Zip layout: the scripts in the root (next to the project's migrations), everything else in debee/.
debee/manifest.json lists every file with its SHA-256 and group: the script (ps1, sh, py) or the
feature (AI, VERSIONTABLE, DOCS) it belongs to, so updateDebee installs only what DEBEESCRIPTS /
DEBEEFEATURES select and can tell an unchanged file from one changed in the project.
Files ship with LF line endings and are hashed that way; updateDebee reads CRLF as LF when it
hashes, so a checkout with Windows line endings still counts as unchanged.
"""

import argparse
import hashlib
import json
import shutil
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MANIFEST_PATH = 'debee/manifest.json'

# (source in the repo, path in the zip, group); a source folder is taken with all its files
LAYOUT = [
    ('postgresql/debee.ps1', 'debee.ps1', 'ps1'),
    ('postgresql/debee.sh', 'debee.sh', 'sh'),
    ('postgresql/debee.py', 'debee.py', 'py'),
    ('postgresql/extract-db-objects.py', 'extract-db-objects.py', 'VERSIONTABLE'),
    ('debee/version_table_template.html', 'debee/version_table_template.html', 'VERSIONTABLE'),
    ('ai', 'debee/ai', 'AI'),
    ('postgresql/README.md', 'debee/README.md', 'DOCS'),
    ('postgresql/CHANGELOG.md', 'debee/CHANGELOG.md', 'DOCS'),
    ('postgresql/docs', 'debee/docs', 'DOCS'),
    ('postgresql/tests', 'debee/examples/tests', 'DOCS'),
]


def collect_files(version: str) -> list:
    """(source path, zip path, group) of every file in the release"""
    layout = list(LAYOUT)
    notes = Path('release-notes') / f'{version}.md'
    if (ROOT / notes).is_file():
        layout.append((notes.as_posix(), f'debee/release-notes/{version}.md', 'DOCS'))
    files = []
    for source, target, group in layout:
        path = ROOT / source
        if path.is_dir():
            for item in sorted(path.rglob('*')):
                if item.is_file() and '__pycache__' not in item.parts and item.suffix != '.pyc':
                    files.append((item, f'{target}/{item.relative_to(path).as_posix()}', group))
        elif path.is_file():
            files.append((path, target, group))
        else:
            sys.exit(f'Error: {source} not found')
    return files


def read_lf_bytes(path: Path) -> bytes:
    """The file with CRLF as LF: what the zip ships and the manifest hashes"""
    return path.read_bytes().replace(b'\r\n', b'\n')


def build(version: str, label: str, out_dir: Path, latest: bool) -> Path:
    files = collect_files(version)
    manifest = {
        'version': label,
        'files': {target: {'sha256': hashlib.sha256(read_lf_bytes(source)).hexdigest(), 'group': group}
                  for source, target, group in files},
    }
    release_dir = out_dir / 'download' / f'v{label}'
    release_dir.mkdir(parents=True, exist_ok=True)
    zip_name = f'debee-{label}.zip'
    zip_path = release_dir / zip_name
    with zipfile.ZipFile(zip_path, 'w', zipfile.ZIP_DEFLATED) as archive:
        for source, target, _ in files:
            info = zipfile.ZipInfo(target, date_time=(2020, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = (0o755 if target.endswith('.sh') else 0o644) << 16
            archive.writestr(info, read_lf_bytes(source))
        info = zipfile.ZipInfo(MANIFEST_PATH, date_time=(2020, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        archive.writestr(info, json.dumps(manifest, indent=2) + '\n')

    digest = hashlib.sha256(zip_path.read_bytes()).hexdigest()
    (release_dir / f'{zip_name}.sha256').write_text(f'{digest}  {zip_name}\n', encoding='utf-8')
    descriptor = json.dumps({'version': label, 'zip': zip_name, 'sha256': digest}, indent=2) + '\n'
    (release_dir / 'debee.json').write_text(descriptor, encoding='utf-8')
    if latest:
        latest_dir = out_dir / 'latest' / 'download'
        latest_dir.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(release_dir / 'debee.json', latest_dir / 'debee.json')
    return zip_path


def main() -> int:
    parser = argparse.ArgumentParser(description='Build a debee release zip, its .sha256 and debee.json')
    parser.add_argument('version', help='version of the tree (release notes are release-notes/VERSION.md)')
    parser.add_argument('out_dir', help='output folder')
    parser.add_argument('--latest', action='store_true', help='also write latest/download/debee.json')
    parser.add_argument('--as-version', help='label the package with this version instead')
    args = parser.parse_args()

    zip_path = build(args.version, args.as_version or args.version, Path(args.out_dir), args.latest)
    with zipfile.ZipFile(zip_path) as archive:
        for name in archive.namelist():
            print(name)
    print(f'Built {zip_path}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
