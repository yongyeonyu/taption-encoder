"""Run with settingscheck Debug .app, empty directory and optional 24000/30000/60000 numerator. Requires FFmpeg."""
import csv
import json
import os
from pathlib import Path
import subprocess as sp
import sys

app, root = map(lambda arg: Path(arg).resolve(), sys.argv[1:3])
rate = int(sys.argv[3]) if len(sys.argv)>3 else 30000
if rate not in (24000, 30000, 60000):
    sys.exit("Unsupported test rate")
bundle = sp.check_output(['plutil', '-extract', 'CFBundleIdentifier', 'raw', app/'Contents/Info.plist'], text=True)
if bundle.strip() != 'com.bokki.encoder.settingscheck':
    sys.exit('Requires isolated settingscheck bundle')
root.mkdir(parents=True, exist_ok=True)
ff = ['ffmpeg', '-nostdin', '-v', 'error', '-filter_threads', '1', '-threads', '1']
clips = [
    ('h264.mp4', 'libx264 -bf 3', 'aac'),
    ('hevc.mp4', 'libx265 -x265-params pools=1:log-level=error -tag:v hvc1', 'aac'),
    ('prores.mov', 'prores_ks -profile:v 2 -pix_fmt yuv422p10le', 'pcm_s16le'),
    ('vp9.webm', 'libvpx-vp9 -cpu-used 6', 'libvorbis'),
    ('av1.mkv', 'libaom-av1 -cpu-used 8', 'aac'),
    ('mpeg4.mp4', 'mpeg4 -q:v 3', 'aac'),
    ('mjpeg.avi', 'mjpeg -q:v 4 -pix_fmt yuvj420p', 'pcm_s16le'),
    ('mpeg2.mpg', 'mpeg2video -bf 2 -q:v 3', 'mp2'),
    ('wmv.wmv', 'wmv2', 'wmav2'),
    ('ffv1.mkv', 'ffv1', 'pcm_s16le'),
    ('theora.ogv', 'libtheora -q:v 7', 'libvorbis'),
    ('vp8.webm', 'libvpx -cpu-used 6', 'libvorbis'),
]
# A distinct eight-bit picture number, robust to color conversion and lossy encoding.
def make(path, codec, audio):
    width, height = 320, 180
    frame = bytearray([128]) * (width * height * 3 // 2)
    frames = bytearray()
    for i in range(120):
        row = b''.join(bytes([220 if (i+1) & (1 << bit) else 32])*40 for bit in range(8))
        frame[:width*height] = row*height
        frames.extend(frame)
    sp.run(ff + ['-f','rawvideo','-pixel_format','yuv420p','-s','320x180','-r',f'{rate}/1001',
        '-i','pipe:0','-f','lavfi','-i',f'sine=frequency=660:sample_rate=48000:duration={120*1001/rate}',
        '-c:a',audio,'-threads:v','1','-c:v'] + codec.split() + [path], input=frames, check=True)

def inspect(path):
    data = json.loads(sp.check_output(['ffprobe','-v','error','-show_streams','-show_packets',
        '-show_entries','stream=codec_type,codec_name,avg_frame_rate:packet=pts_time,codec_type','-of','json',path]))
    video, = [s for s in data['streams'] if s['codec_type']=='video']
    pts = sorted(float(p['pts_time']) for p in data['packets'] if p['codec_type']=='video' and 'pts_time' in p)
    sound = any(p['codec_type']=='audio' for p in data['packets'])
    raw = sp.check_output(ff + ['-i',path,'-vf','scale=8:1:flags=area,format=gray',
        '-fps_mode','passthrough','-f','rawvideo','-'])
    ids = [sum((v>128)<<bit for bit,v in enumerate(raw[k:k+8])) for k in range(0,len(raw),8)]
    return video, ids, pts, sound

def run(name, codec, audio, target):
    folder = root/(Path(name).stem+'-to-'+target)
    src = folder/'inputs'/name
    src.parent.mkdir(parents=True)
    (folder/'out').mkdir()
    make(src,codec,audio)
    video, ids, _, _ = inspect(src)
    if ids != list(range(1,121)):
        raise ValueError('invalid fixture')
    with (folder/'run.log').open('w') as log:
        sp.run([app/'Contents/MacOS/BOKKI Encoder','--bokki-output-folder',folder/'out'],
            env=dict(os.environ,TMPDIR=str(folder)+'/',BOKKI_SETTINGS_CHECK=str(folder),BOKKI_FRAME_CHECK=target),
            stdout=log,stderr=sp.STDOUT,timeout=120,check=True)
    dst, = (folder/'out').glob('*.mp4')
    output, result, pts, sound = inspect(dst)
    mismatch = sum(a!=b for a,b in zip(ids,result)) + abs(len(ids)-len(result))
    drift = max(abs(t-pts[0]-i*1001/rate) for i,t in enumerate(pts))
    ok = output['codec_name']==target and not mismatch and len(pts)==len(ids) and drift<0.001 and sound
    return ['PASS' if ok else 'FAIL',video['codec_name'],target,len(ids),len(result),mismatch,
            output['avg_frame_rate'],round(drift*1000,4),sound]

failed = False
with (root/'results.csv').open('x') as stream:
    writer = csv.writer(stream)
    writer.writerow(['status','input','target','source_frames','output_frames','wrong_ids','fps','max_pts_error_ms','audio'])
    for name, codec, audio in clips:
        for target in (['hevc','h264'] if name in ('h264.mp4','hevc.mp4') else ['hevc']):
            try:
                row = run(name,codec,audio,target)
            except Exception as error:
                row = ['ERROR',name,target,type(error).__name__]
            print(*row,flush=True)
            failed |= row[0]!='PASS'
            writer.writerow(row)
            stream.flush()
sys.exit(int(failed))
