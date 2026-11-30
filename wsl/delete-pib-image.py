#!/usr/bin/env python3
"""Interactively remove one locally generated PIB image set from a catalog."""
import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
from contextlib import nullcontext
from pathlib import Path
from urllib.parse import unquote, urlsplit


PENDING_DELETE_NAME = '.pib-image-delete-pending.json'


def write_json_atomic(path, data):
    fd, temporary = tempfile.mkstemp(prefix=path.name + '.', suffix='.part', dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as output:
            json.dump(data, output, indent=2, ensure_ascii=False)
            output.write('\n')
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def pending_delete_paths(pending, catalog_path, workspace):
    if pending.get('version') != 1 or pending.get('catalog') != str(catalog_path) or pending.get('workspace') != str(workspace):
        raise ValueError('pending deletion does not match this catalog and workspace')
    files = pending.get('files')
    remaining = pending.get('remaining')
    if not isinstance(pending.get('entry'), dict) or not isinstance(files, list) or not isinstance(remaining, list):
        raise ValueError('pending deletion journal has an invalid format')
    if not all(isinstance(item, str) for item in files + remaining) or len(set(files)) != len(files) or len(set(remaining)) != len(remaining) or not set(remaining) <= set(files):
        raise ValueError('pending deletion journal has an invalid file list')

    directories = [catalog_path.parent, workspace / 'prepared', workspace / 'captures']
    for directory in directories:
        if directory.is_symlink() or not directory.is_dir():
            raise ValueError(f'cannot safely resume deletion; expected a real directory: {directory}')
    allowed_parents = {directory.resolve(strict=True) for directory in directories}
    entry_url = pending['entry'].get('url')
    if not isinstance(entry_url, str):
        raise ValueError('pending deletion entry has no image URL')
    parsed_url = urlsplit(entry_url)
    if parsed_url.scheme != 'file' or parsed_url.netloc or parsed_url.query or parsed_url.fragment:
        raise ValueError('pending deletion entry does not use a local file URL')
    filename = Path(unquote(parsed_url.path)).name
    if not filename.endswith('.img.zst'):
        raise ValueError('pending deletion entry does not name a compressed PIB image')
    name = filename[:-len('.img.zst')]
    if not re.fullmatch(r'[A-Za-z0-9._-]+', name) or '..' in name:
        raise ValueError('pending deletion entry has an invalid image name')
    expected = {
        catalog_path.parent / filename,
        catalog_path.parent / (name + '.rpi-imager-manifest'),
        workspace / 'prepared' / (name + '-report.txt'),
        workspace / 'prepared' / (name + '.img'),
    }
    source = pending.get('source_capture')
    if source is not None:
        source_path = Path(source) if isinstance(source, str) else Path('/')
        if source_path.parent != workspace / 'captures' or not source_path.name.endswith('-source.img'):
            raise ValueError('pending deletion journal has an invalid source capture path')
        expected.update((source_path, Path(str(source_path) + '.capture-report')))
    required = {
        catalog_path.parent / filename,
        catalog_path.parent / (name + '.rpi-imager-manifest'),
        workspace / 'prepared' / (name + '-report.txt'),
    }
    paths = {}
    for value in files:
        path = Path(value)
        if not path.is_absolute() or path.name != value.rsplit('/', 1)[-1] or path.parent.resolve(strict=True) not in allowed_parents:
            raise ValueError(f'pending deletion path is outside the expected artifact directories: {value}')
        if '..' in path.name or not re.fullmatch(r'[A-Za-z0-9._-]+', path.name):
            raise ValueError(f'pending deletion has an invalid artifact name: {value}')
        if path not in expected:
            raise ValueError(f'pending deletion path does not match its image set: {value}')
        paths[value] = path
    if not required <= set(paths.values()):
        raise ValueError('pending deletion journal is missing required image-set files')
    return paths


def finish_pending_delete(journal_path, catalog_path, workspace, verbose):
    if journal_path.is_symlink() or not journal_path.is_file():
        raise ValueError(f'pending deletion journal is not a regular file: {journal_path}')
    pending = json.loads(journal_path.read_text(encoding='utf-8'))
    paths = pending_delete_paths(pending, catalog_path, workspace)

    remaining = list(pending['remaining'])
    try:
        catalog = json.loads(catalog_path.read_text(encoding='utf-8'))
        entries = catalog['os_list']
        matches = [item for item in entries if item == pending['entry']]
        if len(matches) > 1:
            raise ValueError('pending image entry appears more than once in the catalog; inspect it manually')
        if matches:
            entries.remove(matches[0])
            write_json_atomic(catalog_path, catalog)

        for value in remaining.copy():
            path = paths[value]
            if path.is_symlink():
                raise ValueError(f'refusing to delete a symbolic link while resuming: {path}')
            if path.exists():
                if not path.is_file():
                    raise ValueError(f'refusing to delete a non-regular file while resuming: {path}')
                if subprocess.run(['fuser', '-s', str(path)], check=False).returncode != 1 or subprocess.check_output(['losetup', '-j', str(path)], text=True).strip():
                    raise ValueError(f'file is open or attached to a loop device; deletion paused: {path}')
                path.unlink()
                if verbose:
                    print(f'Deleted: {path}')
            remaining.remove(value)
            pending['remaining'] = remaining
            write_json_atomic(journal_path, pending)
        journal_path.unlink()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        completed = [value for value in pending['files'] if value not in remaining]
        print(f'ERROR: deletion paused: {error}', file=sys.stderr)
        print(f'Already deleted ({len(completed)}):', file=sys.stderr)
        for value in completed:
            print(f'  {value}', file=sys.stderr)
        print(f'Still pending ({len(remaining)}):', file=sys.stderr)
        for value in remaining:
            print(f'  {value}', file=sys.stderr)
        print(f'Progress saved in {journal_path}. Rerun this command to resume.', file=sys.stderr)
        raise

    print('Image set deleted.')


def resume_pending_delete(journal_path, catalog_path, workspace, verbose):
    if not journal_path.exists() and not journal_path.is_symlink():
        return None
    if journal_path.is_symlink() or not journal_path.is_file():
        raise ValueError(f'pending deletion journal is not a regular file: {journal_path}')
    pending = json.loads(journal_path.read_text(encoding='utf-8'))
    paths = pending_delete_paths(pending, catalog_path, workspace)
    already_removed = []
    for value in pending['remaining']:
        if paths[value].is_symlink():
            raise ValueError(f'refusing to resume deletion through a symbolic link: {paths[value]}')
        if not paths[value].exists():
            already_removed.append(value)
    if already_removed:
        pending['remaining'] = [value for value in pending['remaining'] if value not in already_removed]
        write_json_atomic(journal_path, pending)
        print('Already removed before the previous run stopped:')
        for value in already_removed:
            print(f'  {value}')
    if not pending['remaining']:
        finish_pending_delete(journal_path, catalog_path, workspace, verbose)
        return True
    print('An interrupted image deletion needs to be resumed:')
    for value in pending['remaining']:
        print(f'  {value}')
    answer = input('Resume deletion? [y/N] ').strip().lower()
    if answer in ('', 'n', 'no'):
        print(f'Deletion remains paused. Rerun this command to continue: {journal_path}')
        return False
    if answer not in ('y', 'yes'):
        sys.exit('ERROR: enter y, n, or press Enter.')
    finish_pending_delete(journal_path, catalog_path, workspace, verbose)
    return True


def offer_orphans(workspace, catalog_dir, verbose):
    captures = workspace / 'captures'
    prepared = workspace / 'prepared'
    work = workspace / 'work'
    if captures.is_symlink() or prepared.is_symlink() or work.is_symlink():
        sys.exit('ERROR: workspace subdirectories must not be symbolic links.')
    protected = set()
    manifests = [catalog_dir / 'pib-images.rpi-imager-manifest', *catalog_dir.glob('*.rpi-imager-manifest')]
    for manifest in manifests:
        if manifest.is_symlink():
            sys.exit(f'ERROR: cannot inspect symbolic-link manifest: {manifest}')
        for entry in json.loads(manifest.read_text(encoding='utf-8')).get('os_list', []):
            filename = Path(unquote(urlsplit(entry.get('url', '')).path)).name
            if not filename.endswith('.img.zst'):
                sys.exit(f'ERROR: cannot safely identify image in manifest: {manifest}')
            name = filename[:-len('.img.zst')]
            if not re.fullmatch(r'[A-Za-z0-9._-]+', name) or '..' in name:
                sys.exit(f'ERROR: invalid image name in manifest: {manifest}')
            protected.add(catalog_dir / filename)
            protected.add(prepared / (name + '.img'))
            report = prepared / (name + '-report.txt')
            if report.is_symlink() or not report.is_file():
                sys.exit(f'ERROR: cannot check manifest source without report: {report}')
            paths = re.findall(r'^\[pib-image\] Source capture: (.+) \(bytes=', report.read_text(encoding='utf-8'), re.MULTILINE)
            if len(paths) != 1:
                sys.exit(f'ERROR: cannot identify manifest source from report: {report}')
            protected.add(Path(paths[0]))

    removed = False
    while True:
        candidates = []
        skipped = []
        for path in [*captures.glob('*-source.img'), *captures.glob('*-source.img.part'), *prepared.glob('*.img'), *work.glob('pib-image-work.*/changes.img'), *catalog_dir.glob('*.img.zst')]:
            if path in protected:
                continue
            if path.is_symlink() or path.parent.is_symlink() or not path.is_file():
                skipped.append((path, 'symbolic link or not a regular file'))
                continue
            if path.parent == catalog_dir:
                build_report = prepared / (path.name.removesuffix('.img.zst') + '-report.txt')
                if build_report.is_symlink() or not build_report.is_file():
                    skipped.append((path, f'build report missing or symbolic link: {build_report}'))
                    continue
                report_text = build_report.read_text(encoding='utf-8')
                if 'Build stopped during:' not in report_text and 'Build complete.' not in report_text:
                    skipped.append((path, 'build report does not show completion; build may still be active'))
                    continue
            if subprocess.check_output(['losetup', '-j', str(path)], text=True).strip():
                skipped.append((path, 'attached to a loop device'))
                continue
            # fuser identifies open files as well as loop-device backing files.
            if subprocess.run(['fuser', '-s', str(path)], check=False).returncode != 1:
                skipped.append((path, 'open by a process or file-use check failed'))
                continue
            lock_path = Path(str(path) + ('.lock' if path.name.endswith('.part') else '.part.lock'))
            if lock_path.exists():
                if lock_path.is_symlink() or not lock_path.is_file():
                    skipped.append((path, f'capture lock is not a regular file: {lock_path}'))
                    continue
                with lock_path.open('r') as capture_lock:
                    try:
                        fcntl.flock(capture_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        skipped.append((path, 'capture lock is held by another process'))
                        continue
            candidates.append(path)
        if skipped:
            print('Skipped files (not offered for deletion):')
            for path, reason in skipped:
                print(f'  {path} — {reason}')
        if not candidates:
            print('No inactive unreferenced image files found.')
            return removed
        print('Unreferenced image files (may contain recoverable data):')
        for index, path in enumerate(candidates, 1):
            size = path.stat().st_blocks * 512
            display_size = f'{size / 1073741824:.1f} GiB' if size >= 1073741824 else f'{size / 1024:.0f} KiB'
            display_path = path.relative_to(workspace) if path.is_relative_to(workspace) else path.name
            print(f'{index}. {display_path} — {display_size} allocated')
        choice = input('Orphan number (Enter to continue to catalog): ').strip()
        if not choice:
            return removed
        if not choice.isdigit() or not 1 <= int(choice) <= len(candidates):
            sys.exit('ERROR: invalid orphan selection.')
        path = candidates[int(choice) - 1]
        print(f'Permanently delete: {path}')
        confirmation = input('Delete this file? [y/N] ').strip().lower()
        if confirmation in ('', 'n', 'no'):
            continue
        if confirmation not in ('y', 'yes'):
            sys.exit('ERROR: enter y, n, or press Enter.')
        lock_path = Path(str(path) + ('.lock' if path.name.endswith('.part') else '.part.lock'))
        if lock_path.is_symlink():
            sys.exit(f'ERROR: capture lock is a symbolic link: {lock_path}')
        with (lock_path.open('r') if lock_path.is_file() else nullcontext()) as capture_lock:
            if capture_lock:
                try:
                    fcntl.flock(capture_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    sys.exit(f'ERROR: capture is active: {path}')
            if path.is_symlink() or not path.is_file() or subprocess.run(['fuser', '-s', str(path)], check=False).returncode != 1 or subprocess.check_output(['losetup', '-j', str(path)], text=True).strip():
                sys.exit(f'ERROR: file is no longer safe to delete: {path}')
            path.unlink()
        removed = True
        print(f'Deleted: {path.name}' if verbose else 'Unreferenced image file deleted.')


def main():
    if len(sys.argv) not in (3, 4) or (len(sys.argv) == 4 and sys.argv[3] != '--verbose'):
        sys.exit('Usage: sudo python3 delete-pib-image.py CATALOG WORKSPACE [--verbose]')
    verbose = len(sys.argv) == 4
    catalog_path = Path(sys.argv[1]).resolve(strict=True)
    workspace = Path(sys.argv[2]).resolve(strict=True)
    if workspace == Path('/'):
        sys.exit('ERROR: refusing to use the WSL filesystem root as a workspace.')
    for directory in (workspace / 'captures', workspace / 'prepared'):
        if directory.is_symlink() or not directory.is_dir():
            sys.exit(f'ERROR: expected a real workspace directory: {directory}')
    if (workspace / 'work').is_symlink():
        sys.exit(f'ERROR: workspace directory must not be a symbolic link: {workspace / "work"}')
    external_mount = Path('/mnt/pib-storage')
    if workspace == external_mount or external_mount in workspace.parents:
        mount_info = subprocess.run(
            ['findmnt', '--noheadings', '--output', 'FSTYPE,LABEL,UUID,OPTIONS', '--mountpoint', str(external_mount)],
            check=False, capture_output=True, text=True,
        )
        fields = mount_info.stdout.split()
        if mount_info.returncode != 0 or len(fields) < 4:
            sys.exit('ERROR: external workspace is not mounted at /mnt/pib-storage.')
        if fields[0] != 'ext4' or fields[1] != 'pib-storage' or 'rw' not in fields[3].split(','):
            sys.exit(f'ERROR: /mnt/pib-storage is not the expected writable pib-storage ext4 filesystem: {mount_info.stdout.strip()}')
    with (catalog_path.parent / '.pib-imager-catalog.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        catalog = json.loads(catalog_path.read_text(encoding='utf-8'))
        entries = catalog['os_list']
        resumed = resume_pending_delete(catalog_path.parent / PENDING_DELETE_NAME, catalog_path, workspace, verbose)
        if resumed is not None:
            return 0 if resumed else 3
        removed_orphan = offer_orphans(workspace, catalog_path.parent, verbose)
        for index, entry in enumerate(entries, 1):
            name = entry.get('name', '(unnamed)')
            match = re.fullmatch(r'PIB template \(([^)]+)\) — pib-template-(\d{8}T\d{6}Z)', name)
            if match:
                stamp = match.group(2)
                name = f'{match.group(1)}  {stamp[:4]}-{stamp[4:6]}-{stamp[6:8]} {stamp[9:11]}:{stamp[11:13]}:{stamp[13:15]} UTC'
            print(f'{index}. {name}')
        if not entries:
            print('Catalog is empty.')
            return 0 if removed_orphan else 3
        choice = input('Image number (Enter to cancel): ').strip()
        if not choice:
            return 0 if removed_orphan else 3
        if not choice.isdigit() or not 1 <= int(choice) <= len(entries):
            sys.exit('ERROR: invalid selection.')
        entry = entries[int(choice) - 1]
        if sum(item.get('url') == entry.get('url') for item in entries) != 1:
            sys.exit('ERROR: multiple catalog entries reference this image.')
        url = urlsplit(entry.get('url', ''))
        if url.scheme != 'file' or url.query or url.fragment:
            sys.exit('ERROR: only local file URLs are supported.')
        if url.netloc.lower() == 'wsl.localhost':
            sys.exit('ERROR: WSL UNC catalog entries require manual inspection.')
        if url.netloc:
            sys.exit('ERROR: network paths are not supported.')
        windows_path = unquote(url.path).lstrip('/')
        image = Path(subprocess.check_output(['wslpath', '-u', windows_path], text=True).strip())
        if image.is_symlink() or image.parent.resolve() != catalog_path.parent or not image.is_file():
            sys.exit('ERROR: image must be an existing regular file beside the catalog.')
        suffix = '.img.zst'
        if not image.name.endswith(suffix):
            sys.exit('ERROR: selected entry is not a PIB compressed image.')
        name = image.name[:-len(suffix)]
        if not re.fullmatch(r'[A-Za-z0-9._-]+', name) or '..' in name:
            sys.exit('ERROR: invalid image name.')
        individual = image.parent / (name + '.rpi-imager-manifest')
        report = workspace / 'prepared' / (name + '-report.txt')
        if report.is_symlink() or not report.is_file():
            sys.exit(f'ERROR: build report not found or is a symbolic link: {report}')
        source_paths = re.findall(r'^\[pib-image\] Source capture: (.+) \(bytes=', report.read_text(encoding='utf-8'), re.MULTILINE)
        if len(source_paths) != 1:
            sys.exit(f'ERROR: expected one source capture path in {report}; found {len(source_paths)}.')
        source = Path(source_paths[0])
        if source.parent != workspace / 'captures' or not source.name.endswith('-source.img'):
            sys.exit(f'ERROR: source capture is outside the workspace captures directory: {source}')
        source_report = Path(str(source) + '.capture-report')
        if (workspace / 'captures').is_symlink() or (workspace / 'prepared').is_symlink():
            sys.exit('ERROR: workspace subdirectories must not be symbolic links.')
        if any(p.is_symlink() for p in (individual, report, source, source_report)):
            sys.exit('ERROR: a related path is a symbolic link.')
        missing = [str(p) for p in (individual, report, source, source_report) if not p.is_file()]
        if missing:
            sys.exit('ERROR: required files not found: ' + ', '.join(missing))
        if entry not in json.loads(individual.read_text(encoding='utf-8')).get('os_list', []):
            sys.exit('ERROR: individual manifest does not match the catalog entry.')
        shared_reports = []
        for other_entry in entries:
            if other_entry is entry:
                continue
            other_name = Path(unquote(urlsplit(other_entry.get('url', '')).path)).name.removesuffix('.img.zst')
            if not re.fullmatch(r'[A-Za-z0-9._-]+', other_name) or '..' in other_name:
                sys.exit('ERROR: another catalog entry has an unrecognized image name; inspect source usage manually.')
            other = workspace / 'prepared' / (other_name + '-report.txt')
            if other.is_symlink() or not other.is_file():
                sys.exit(f'ERROR: cannot check source usage because report is missing or a symbolic link: {other}')
            if str(source) in other.read_text(encoding='utf-8'):
                shared_reports.append(other)
        if subprocess.check_output(['losetup', '-j', str(source)], text=True).strip():
            sys.exit('ERROR: source image is in use by a loop device.')
        files = [image, individual, report]
        legacy_image = workspace / 'prepared' / (name + '.img')
        if legacy_image.is_symlink():
            sys.exit(f'ERROR: prepared image is a symbolic link: {legacy_image}')
        if legacy_image.is_file():
            files.append(legacy_image)
        if shared_reports:
            print('Source capture will be retained because other catalog images reference it:')
            for other in shared_reports:
                print(f'  {other}')
        else:
            files.extend([source, source_report])
        print('\nFiles to permanently delete:')
        for path in files:
            print(f'  {path} ({path.stat().st_size} bytes)')
        print(f'Catalog entry will be removed from: {catalog_path}')
        confirmation = input('Delete these files? [y/N] ').strip().lower()
        if confirmation in ('', 'n', 'no'):
            print('Cancelled.')
            return 3
        if confirmation not in ('y', 'yes'):
            sys.exit('ERROR: enter y, n, or press Enter.')
        journal_path = catalog_path.parent / PENDING_DELETE_NAME
        if journal_path.exists() or journal_path.is_symlink():
            sys.exit(f'ERROR: a pending deletion already exists: {journal_path}')
        write_json_atomic(journal_path, {
            'version': 1,
            'catalog': str(catalog_path),
            'workspace': str(workspace),
            'entry': entry,
            'source_capture': str(source) if not shared_reports else None,
            'files': [str(path) for path in files],
            'remaining': [str(path) for path in files],
        })
        finish_pending_delete(journal_path, catalog_path, workspace, verbose)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, EOFError, subprocess.CalledProcessError) as error:
        sys.exit(f'ERROR: {error}. Review the files and catalog before retrying.')
