"""Export only the public runtime sources, resources and release notices. Never copy Git or user data."""
import hashlib, pathlib, re, shutil, sys
root=pathlib.Path(__file__).resolve().parents[1]
target=pathlib.Path(sys.argv[1]).resolve()
if target.exists(): raise SystemExit("Refusing to replace existing export")
names=[* (root/'public/sources.txt').read_text().splitlines(), *(root/'public/resources.txt').read_text().splitlines(),
       'Resources/Info.plist','build.sh',
       'public/sources.txt','public/resources.txt','public/export_clean.py','README.md','LICENSE','.gitignore']
if len(names)!=len(set(names)): raise SystemExit("Duplicate allowlist entry")
target.mkdir(mode=0o700, parents=False, exist_ok=False)
for name in sorted(names):
    path=pathlib.PurePosixPath(name)
    src=root/path
    if path.is_absolute() or '..' in path.parts or not src.is_file() or src.is_symlink():
        raise SystemExit("Unsafe allowlist entry")
    if src.resolve()!=src or not src.resolve().is_relative_to(root) or src.stat().st_nlink!=1:
        raise SystemExit("Unsafe source path or hard link")
    dest=target/path
    dest.parent.mkdir(parents=True,exist_ok=True)
    shutil.copy2(src,dest)
files=sorted(p for p in target.rglob('*') if p.is_file())
(target/'SHA256SUMS.txt').write_text(''.join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(target)}\n" for p in files))
print(f"Exported {len(files)} allowed files; no .git, private tests, history, account data, credentials or local databases.")
