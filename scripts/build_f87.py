"""Local, incremental Windows build. Run from the source root with Python 3.10+."""
from pathlib import Path
import concurrent.futures, os, subprocess, sys

out = Path('build')
obj = out / 'obj'
obj.mkdir(exist_ok=True, parents=True)
tools = (out / 'tools/llvm-mingw-20261215-ucrt-x86_64/bin').resolve()
os.environ['PATH'] = str(tools) + os.pathsep + os.environ['PATH']
compiler = 'clang++.exe'
flags = '-std=c++17 -Os -municode -D_WIN32_WINNT=0x0A00 -DWINVER=0x0A00 -ffunction-sections -fdata-sections -Wno-unused-command-line-argument'.split()
libs = 'hid setupapi cfgmgr32 ole32 oleaut32 comctl32 gdi32 runtimeobject ws2_32 winhttp bcrypt version bluetoothapis d3d11 dxgi d2d1 dcomp dwmapi'.split()
def run(args):
    subprocess.run(list(map(str,args)),check=True)
def compile_one(src):
    dest = obj / (src.parent.name + '_' + src.stem + '.o')
    dep = dest.with_suffix('.d')
    if dest.exists() and dep.exists():
        paths = dep.read_text(encoding='utf-8').split(': ',1)[1].replace('\\\n',' ').split()
        if all(Path(p).exists() and Path(p).stat().st_mtime_ns < dest.stat().st_mtime_ns for p in paths):
            return dest
    run([compiler,*flags,'-MMD','-MF',dep,'-c',src,'-o',dest])
    return dest
def main():
    run(['pwsh.exe','-NoProfile','-File','scripts/generate-version.ps1','-Version','1.1.5','-Channel','dev'])
    files = sorted(Path('lang').glob('*.txt'))
    (out / 'languages.txt').write_bytes(b''.join(b'@file '+p.stem.encode()+b'\r\n'+p.read_bytes()+b'\r\n' for p in files))
    run(['windres.exe','-i','res/app.rc','-o','build/app_res.o','-I','res','-I','build'])
    sources = sorted([*Path('src').glob('*.cpp'), *Path('src/drivers').glob('*.cpp')])
    objects=[]
    failed=[]
    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        work={pool.submit(compile_one,p):p for p in sources}
        for f in concurrent.futures.as_completed(work):
            try:
                objects.append(f.result())
                if len(objects)%30==0: print(len(objects),'/',len(sources),flush=True)
            except Exception as e:
                failed.append(str(work[f]))
                print(e,flush=True)
    if failed: sys.exit('Failed: '+', '.join(failed))
    run([compiler,'-municode','-mwindows','-static','-s','-Wl,--gc-sections',*sorted(objects),'build/app_res.o','-o','build/BatteryHub.exe',*['-l'+lib for lib in libs]])
    print('Built build/BatteryHub.exe')
if __name__=='__main__':
    main()
