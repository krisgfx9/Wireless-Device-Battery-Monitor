"""Stage the unsigned Windows exe and its corresponding source, without runtime data."""
from hashlib import sha256
from pathlib import Path
from shutil import copyfile
from subprocess import check_output
from zipfile import ZipFile, ZIP_DEFLATED

extra = ['src/f87_passive.h', 'src/ignored_devices.h', 'scripts/build_f87.py',
         'scripts/package_f87.py', 'tests/f87_passive_test.cpp',
         'tests/f87_listen_check.cpp', 'docs/f87-windows.md', 'F87-使用说明.txt']
files = set(check_output(['git', 'ls-files', '-z']).decode('utf-8').strip('\0').split('\0'))
files.update(extra)
dest = Path('portable')
dest.mkdir(exist_ok=True)
exe = Path('build/BatteryHub.exe')
digest = sha256(exe.read_bytes()).hexdigest()
for file in [exe, Path('LICENSE'), Path('F87-使用说明.txt')]:
    target = dest / file.name
    if not target.exists() or file.read_bytes() != target.read_bytes():
        copyfile(file, target)
(dest / 'SHA256.txt').write_text(digest + '  BatteryHub.exe\n', encoding='ascii')
archive = Path('BatteryHub-F87-v1.1.5-x64.zip')
with ZipFile(archive, 'w', ZIP_DEFLATED) as z:
    for name in ['BatteryHub.exe', 'LICENSE', 'F87-使用说明.txt', 'SHA256.txt']:
        z.write(dest / name, 'BatteryHub-F87/' + name)
    for name in sorted(files):
        if name.startswith(('build/', 'portable/', '.git/')):
            continue
        z.write(name, 'BatteryHub-F87/source/' + name)
with ZipFile(archive) as z:
    assert z.testzip() is None
    assert sha256(z.read('BatteryHub-F87/BatteryHub.exe')).hexdigest() == digest
    assert all('F87-status.txt' not in f for f in z.namelist())
    print(archive, archive.stat().st_size, 'bytes,', len(z.namelist()), 'files verified')
    print('SHA256 of executable:', digest)
