"""Generate numbered CFR/VFR/HDR fixtures, or compare a directory of Encoder outputs."""
import sys, subprocess as sp, json, array, pathlib
root=pathlib.Path(sys.argv[1])
ff=['ffmpeg','-nostdin','-loglevel','error','-threads','2','-filter_threads','1']
cases={'long':(54000,320,180),'vfr':(600,640,360),'hlg':(60,3840,2160),'pq':(60,3840,2160),'hlg10':(60,3840,2160)}
def generate(key,n,w,h):
    hdr=key in ('hlg','pq','hlg10')
    vf='null'
    opts=['-c:v','libx264','-preset','veryfast','-crf','16','-bf','3']
    if key=='vfr':
        vf="setpts='if(lt(N,300),N,300+(N-300)*2)'"
    if hdr:
        vf='format=yuv422p10le' if key=='hlg' else 'format=yuv420p10le'
        opts=(['-c:v','prores_ks','-profile:v','2'] if key=='hlg' else
              ['-c:v','libx265','-preset','ultrafast','-x265-params','pools=2:log-level=error','-tag:v','hvc1'])
        opts+=['-color_primaries','bt2020','-colorspace','bt2020nc','-color_trc','arib-std-b67' if key!='pq' else 'smpte2084']
    dur=(900 if key=='vfr' else n)*1001/30000
    cmd=ff+['-f','rawvideo','-pix_fmt','yuv420p','-s',f'{w}x{h}','-r','30000/1001','-i','pipe:0',
            '-f','lavfi','-i',f'aevalsrc=if(lt(mod(t+0.5\\,10)\\,0.08)\\,0.7*sin(2*PI*990*t)\\,0):s=48000:d={dur}',
            '-vf',vf,'-fps_mode','passthrough','-threads:v','2']+opts+['-c:a','aac',str(root/'inputs'/(key+'.mov'))]
    proc=sp.Popen(cmd,stdin=sp.PIPE)
    uv=bytes([128])*(w*h//2)
    for i in range(n):
        row=b''.join(bytes([220 if (i+1)&(1<<b) else 32])*(w//16) for b in range(16))
        proc.stdin.write(row*h+uv)
    proc.stdin.close()
    if proc.wait():raise RuntimeError(key)
    if hdr:
        src=root/'inputs'/(key+'.mov')
        tmp=root/(key+'.tagged.mov')
        t=16 if key=='pq' else 18
        bsf=(f'prores_metadata=color_primaries=9:color_trc={t}:colorspace=9' if key=='hlg' else
             f'hevc_metadata=colour_primaries=9:transfer_characteristics={t}:matrix_coefficients=9')
        sp.run(ff+['-i',src,'-c','copy','-bsf:v',bsf,'-color_primaries:v','9','-color_trc:v',str(t),
                   '-colorspace:v','9','-movflags','+write_colr',tmp],check=True)
        tmp.replace(src)
    print('generated',key,flush=True)
if len(sys.argv)==2:
    (root/'inputs').mkdir(parents=True,exist_ok=False)
    for key,args in cases.items():generate(key,*args)

def inspect(f):
    meta=json.loads(sp.check_output(['ffprobe','-v','error','-select_streams','v','-show_entries','stream=width,height,codec_name,color_primaries,color_space,color_transfer,pix_fmt:packet=pts_time','-of','json',f]))
    pts=sorted(float(p['pts_time']) for p in meta['packets'])
    raw=sp.check_output(ff+['-i',f,'-vf','scale=16:1:flags=area,format=gray','-fps_mode','passthrough','-f','rawvideo','-'])
    ids=[sum((v>128)<<b for b,v in enumerate(raw[i:i+16])) for i in range(0,len(raw),16)]
    return meta['streams'][0],pts,ids

def pulses(f):
    proc=sp.Popen(ff+['-i',f,'-vn','-ar','8000','-ac','1','-f','s16le','-'],stdout=sp.PIPE)
    at=0
    hits=[]
    while block:=proc.stdout.read(160000):
        samples=array.array('h',block)
        idx=next((i for i,v in enumerate(samples) if abs(v)>8000),None)
        if idx is not None:hits.append((at+idx)/8000)
        at+=len(samples)
    if proc.wait() != 0:
        raise sp.CalledProcessError(proc.returncode, proc.args)
    return hits
if len(sys.argv)>2:
    outputs=sorted(pathlib.Path(sys.argv[2]).glob('*.mp4'))
    if not outputs:raise ValueError('No outputs')
    expected=sorted(p.stem for p in (root/'inputs').glob('*.mov') if p.stem in cases)
    received=sorted(p.stem.split('_')[0] for p in outputs)
    if received != expected:
        raise ValueError(f'Expected one output per fixture: {expected}, got {received}')
    for dst in outputs:
        key=dst.stem.split('_')[0]
        src=root/'inputs'/(key+'.mov')
        orig,t,ids=inspect(src)
        if key in ('hlg','pq','hlg10'):
            transfer='smpte2084' if key=='pq' else 'arib-std-b67'
            if (orig.get('color_primaries'),orig.get('color_space'),orig.get('color_transfer')) != ('bt2020','bt2020nc',transfer):
                raise ValueError(f'Invalid HDR fixture {src}: {orig}')
        out,u,actual=inspect(dst)
        diff=sum(x!=y for x,y in zip(ids,actual))+abs(len(ids)-len(actual))
        err=max(abs(x-y) for x,y in zip(t,u))
        print(key,len(ids),len(actual),'wrong IDs',diff,'max PTS error',err,out,flush=True)
        if ids != list(range(1,cases[key][0]+1)):
            raise ValueError(f'Invalid source frame sequence: {src}')
        if diff or len(t)!=len(u) or len(t)!=len(ids) or err>=0.001 or out['codec_name']!='hevc':
            raise ValueError(f'Invalid frame sequence, timestamps or codec: {dst}')
        if key in ('hlg','hlg10','pq'):
            if (out['pix_fmt'],out['color_primaries'],out['color_space'],out['color_transfer']) != (
                    'yuv420p10le','bt2020','bt2020nc',transfer):
                raise ValueError(f'Invalid HDR output: {dst}: {out}')
            if (out['width'],out['height']) != (3840,2160):
                raise ValueError(f'Invalid HDR dimensions: {dst}')
        if key=='long':
            a,b=pulses(src),pulses(dst)
            print('audio pulses',len(a),len(b),'max shift ms',max(abs(x-y) for x,y in zip(a,b))*1000,flush=True)
            if len(a)!=180 or len(b)!=180 or any(abs(x-y)>=0.005 for x,y in zip(a,b)):
                raise ValueError(f'Invalid audio pulse count or timing: {dst}')
