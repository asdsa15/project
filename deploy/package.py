"""Run after npm run build --workspace server. Never archive the workspace recursively."""
import hashlib
import tarfile
from pathlib import Path

VERSION = '2.5.10'
root = Path(__file__).resolve().parents[1]
out = root / 'release' / VERSION
out.mkdir(parents=True, exist_ok=True)
files = {}
for p in (root / 'server/src').rglob('*'):
    if p.suffix not in ('.ts', '.sql') or p.name.endswith('.d.ts'):
        continue
    rel = p.relative_to(root / 'server/src')
    if rel.suffix == '.ts':
        rel = rel.with_suffix('.js')
    files['dist/'+rel.as_posix()] = root / 'server/dist' / rel
for name in ('install.sh', 'rollback.sh', 'compose.patch.yml'):
    files[name] = root / 'deploy/offline'/name
secrets = []
for env in (root/'.env', root/'server/.env'):
    if env.exists():
        for line in env.read_text(encoding='utf-8-sig').splitlines():
            k, _, v = line.partition('=')
            if k.strip() in ('LIFEOS_ADMIN_KEY', 'LLM_API_KEY', 'SHARED_WEBHOOK_URL') and len(v.strip()) >= 8:
                secrets.append(v.strip().strip('"').strip("'").encode())
artifact = out/f'LifeOS-server-{VERSION}-offline.tar.gz'
for name, p in files.items():
    if not p.is_file() or p.is_symlink() or '.env' in name or any(s in p.read_bytes() for s in secrets):
        raise RuntimeError('Unsafe or missing release file: '+name)
with tarfile.open(artifact, 'w:gz') as tf:
    for name, p in sorted(files.items()):
        info = tf.gettarinfo(str(p), f'upgrade-{VERSION}/'+name)
        info.mode = 0o755 if name.endswith('.sh') else 0o644
        with p.open('rb') as stream:
            tf.addfile(info, stream)
with tarfile.open(artifact) as tf:
    assert len(tf.getmembers()) == len(files)
    for entry in tf:
        assert entry.isfile() and tf.extractfile(entry).read() == files[entry.name.split('/', 1)[1]].read_bytes()
print(artifact.name, artifact.stat().st_size, len(files), hashlib.sha256(artifact.read_bytes()).hexdigest())
