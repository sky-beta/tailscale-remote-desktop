import os, json, time, threading, http.server, urllib.request
import websocket
from pathlib import Path
class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self,*a,**kw): super().__init__(*a,directory='/tmp',**kw)
    def log_message(self,*a): pass
server=http.server.ThreadingHTTPServer(('127.0.0.1',8765),Handler)
threading.Thread(target=server.serve_forever,daemon=True).start()
Path('/tmp/bench.html').write_text('<html><body style="margin:0;background:black"><video id="v" autoplay loop muted playsinline src="test1080p.mp4"></video></body></html>')
req=urllib.request.Request('http://127.0.0.1:9222/json/new?http://127.0.0.1:8765/bench.html',method='PUT')
page=json.load(urllib.request.urlopen(req))
ws=websocket.create_connection(page['webSocketDebuggerUrl'],suppress_origin=True,timeout=10)
serial=0
def call(method,params=None):
    global serial
    serial+=1; n=serial
    ws.send(json.dumps({'id':n,'method':method,'params':params or {}}))
    while True:
        r=json.loads(ws.recv())
        if r.get('id')==n:
            if 'error' in r: raise RuntimeError(r['error'])
            return r.get('result',{})
def js(expr): return call('Runtime.evaluate',{'expression':expr,'returnByValue':True})['result'].get('value')
def cpu():
    total=0
    for p in Path('/proc').glob('[0-9]*/stat'):
        try:
            cmd=(p.parent/'cmdline').read_bytes()
            if b'/opt/google/chrome/' not in cmd: continue
            f=p.read_text().rsplit(')',1)[1].split()
            total+=int(f[11])+int(f[12])
        except (OSError,ValueError): pass
    return total/os.sysconf('SC_CLK_TCK')
time.sleep(3)
rows=[]
for width in (1920,1280):
    call('Emulation.setDeviceMetricsOverride',{'width':width,'height':int(width*9/16),'deviceScaleFactor':1,'mobile':False})
    js('v.style.width="100vw";v.play();')
    time.sleep(2)
    q0=js('v.getVideoPlaybackQuality().toJSON ? v.getVideoPlaybackQuality().toJSON() : ({total:v.getVideoPlaybackQuality().totalVideoFrames,dropped:v.getVideoPlaybackQuality().droppedVideoFrames})')
    t0=time.monotonic(); c0=cpu(); time.sleep(12)
    percent=(cpu()-c0)/(time.monotonic()-t0)*100
    q=js('({width:v.videoWidth,height:v.videoHeight,currentTime:v.currentTime,paused:v.paused,total:v.getVideoPlaybackQuality().totalVideoFrames,dropped:v.getVideoPlaybackQuality().droppedVideoFrames})')
    if q['width']!=1920 or q['height']!=1080 or q['paused']: raise RuntimeError('1080p playback not confirmed')
    rows.append({'display_width':width,'chrome_cpu_percent_one_core':round(percent,1),'logical_cpus':os.cpu_count(),'machine_capacity_percent':round(percent/os.cpu_count(),1),'video':q,'frames_before':q0})
Path('/tmp/video-benchmark.json').write_text(json.dumps({'clip':'generated H264 1920x1080 30fps test pattern','environment':'Xvfb software rendering; excludes RDP encoding/network','samples':rows},indent=2))
print(json.dumps(rows))
call('Page.navigate',{'url':'about:blank'})
ws.close();server.shutdown()
