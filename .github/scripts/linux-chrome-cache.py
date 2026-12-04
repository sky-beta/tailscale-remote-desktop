import os, sys, io, tarfile, base64, subprocess, json, tempfile
from pathlib import Path
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
repo=os.environ['CACHE_REPO']
key=base64.b64decode(os.environ['CACHE_KEY'],validate=True)
profile=Path('/home/chromeuser/.config/linux-chrome-profile')
asset='linux-chrome-session.enc'
tag='linux-chrome-state'
def gh(*args):
    return subprocess.run(['gh',*args],check=True,capture_output=True)
def restore():
    # Missing first snapshot is normal; other failures must be visible.
    r=subprocess.run(['gh','api',f'repos/{repo}/releases/tags/{tag}'],capture_output=True)
    if r.returncode:
        if b'404' in r.stderr: print('No Linux session snapshot yet'); return
        raise RuntimeError('Cannot read private Linux session cache')
    release=json.loads(r.stdout)
    if not any(a['name']==asset for a in release['assets']): return
    with tempfile.TemporaryDirectory() as d:
        gh('release','download',tag,'--repo',repo,'--pattern',asset,'--dir',d)
        blob=Path(d,asset).read_bytes()
        data=AESGCM(key).decrypt(blob[:12],blob[12:],b'linux-chrome-v1')
    profile.mkdir(parents=True,exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(data),mode='r:gz') as t:
        t.extractall(profile,filter='data')
    print('Restored encrypted Linux Chrome session')
def save():
    if not profile.exists(): print('Chrome profile not created yet'); return
    stream=io.BytesIO()
    with tarfile.open(fileobj=stream,mode='w:gz') as t:
        def allowed(info):
            parts=Path(info.name).parts
            if any(p in ('Cache','Code Cache','GPUCache','Crashpad','SingletonLock','SingletonCookie','SingletonSocket') for p in parts): return None
            if info.issym() or info.islnk(): return None
            return info
        t.add(profile,arcname='.',filter=allowed)
    nonce=os.urandom(12)
    blob=nonce+AESGCM(key).encrypt(nonce,stream.getvalue(),b'linux-chrome-v1')
    r=subprocess.run(['gh','release','view',tag,'--repo',repo],capture_output=True)
    if r.returncode: gh('release','create',tag,'--repo',repo,'--title','Encrypted Linux Chrome state','--notes','Encrypted browser profile only')
    with tempfile.TemporaryDirectory() as d:
        p=Path(d,asset); p.write_bytes(blob)
        gh('release','upload',tag,str(p),'--repo',repo,'--clobber')
    print('Saved encrypted Linux Chrome session')
{'restore':restore,'save':save}[sys.argv[1]]()
