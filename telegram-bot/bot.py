import os, threading, re, time, asyncio, json, mimetypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, quote
os.makedirs('files',exist_ok=True)
SIZES={}
try: SIZES=json.load(open('files/.sizes.json'))
except Exception: pass
def save_sizes():
    try: json.dump(SIZES,open('files/.sizes.json','w'))
    except Exception: pass

MIME_EXT={
 'video/mp4':'.mp4','video/quicktime':'.mov','video/x-matroska':'.mkv','video/webm':'.webm','video/x-msvideo':'.avi','video/mpeg':'.mpg','video/3gpp':'.3gp',
 'image/jpeg':'.jpg','image/png':'.png','image/gif':'.gif','image/webp':'.webp','image/bmp':'.bmp','image/heic':'.heic','image/heif':'.heif','image/tiff':'.tiff','image/svg+xml':'.svg',
 'audio/mpeg':'.mp3','audio/mp4':'.m4a','audio/x-m4a':'.m4a','audio/ogg':'.ogg','audio/opus':'.opus','audio/wav':'.wav','audio/x-wav':'.wav','audio/flac':'.flac','audio/aac':'.aac',
 'application/pdf':'.pdf','application/zip':'.zip','application/x-rar-compressed':'.rar','application/x-7z-compressed':'.7z','text/plain':'.txt',
 'application/vnd.android.package-archive':'.apk','application/octet-stream':'.bin',
}
def ext_for(media,kind):
    mime=(getattr(media,'mime_type',None) or '').split(';')[0].strip().lower()
    if mime in MIME_EXT: return MIME_EXT[mime]
    if mime:
        guessed=mimetypes.guess_extension(mime)
        if guessed: return '.jpg' if guessed=='.jpe' else guessed
    return {'photo':'.jpg','video':'.mp4','audio':'.mp3'}.get(kind,'.bin')
def media_name(m,media,kind):
    raw=getattr(media,'file_name',None)
    if raw:
        name=os.path.basename(str(raw).replace('\\','/'))
        stem,ext=os.path.splitext(name)
        if stem and ext: return name
        if stem: return stem+ext_for(media,kind)
    return f"{media.file_unique_id}{ext_for(media,kind)}"
class H(BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def do_HEAD(self): self.serve(True)
    def do_GET(self): self.serve(False)
    def serve(self,head):
        name=os.path.basename(unquote(self.path.split('?')[0]))
        p=os.path.join('files',name)
        total=SIZES.get(name)
        if not name or (total is None and not os.path.isfile(p)):
            self.send_response(404);self.send_header('Content-Length','0');self.end_headers();return
        if total is None: total=os.path.getsize(p)
        start,end=0,total-1
        m=re.match(r'bytes=(\d*)-(\d*)',self.headers.get('Range',''))
        if m:
            if m.group(1): start=int(m.group(1))
            if m.group(2): end=min(int(m.group(2)),total-1)
            if not m.group(1) and m.group(2): start=max(0,total-int(m.group(2)))
            self.send_response(206);self.send_header('Content-Range',f'bytes {start}-{end}/{total}')
        else: self.send_response(200)
        ctype=mimetypes.guess_type(name)[0] or 'application/octet-stream'
        ascii_name=name.encode('ascii','ignore').decode().replace('"','') or 'download'
        self.send_header('Content-Length',str(end-start+1));self.send_header('Accept-Ranges','bytes')
        self.send_header('Content-Type',ctype)
        self.send_header('Content-Disposition',f"attachment; filename=\"{ascii_name}\"; filename*=UTF-8''{quote(name)}")
        self.end_headers()
        if head: return
        pos=start; deadline=time.time()+3600
        while pos<=end and time.time()<deadline:
            try: avail=os.path.getsize(p)
            except OSError: avail=0
            if avail>pos:
                with open(p,'rb') as f:
                    f.seek(pos); d=f.read(min(1048576,end-pos+1,avail-pos))
                if d:
                    try: self.wfile.write(d)
                    except (BrokenPipeError,ConnectionResetError): return
                    pos+=len(d); continue
            time.sleep(0.2)
    def log_message(self,*a): pass
threading.Thread(target=lambda: ThreadingHTTPServer(('0.0.0.0',int(os.environ.get('PORT',8080))),H).serve_forever(),daemon=True).start()
from pyrogram import Client, filters
app=Client('bot',api_id=int(os.environ['API_ID']),api_hash=os.environ['API_HASH'],bot_token=os.environ['BOT_TOKEN'])
@app.on_message(filters.document|filters.video|filters.audio|filters.photo)
async def h(c,m):
    kind='document' if m.document else 'video' if m.video else 'audio' if m.audio else 'photo'
    media=m.document or m.video or m.audio or m.photo
    name=media_name(m,media,kind)
    size=getattr(media,'file_size',0) or 0
    if size: SIZES[name]=size; save_sizes()
    domain=os.environ.get('RAILWAY_PUBLIC_DOMAIN','')
    enc=quote(name)
    await m.reply_text(f'直连（马上点）：https://{domain}/{enc}\nGcore加速（下完点）：https://onedm-harmonyos-zuoshuo3.gcorecdn.com/{enc}' if domain else f'已收到 {name}')
    async def dl():
        try:
            path=await m.download(file_name=f'files/{name}')
            real=os.path.basename(path)
            if real!=name and os.path.isfile(path): os.replace(path,f'files/{name}')
            if os.path.isfile(f'files/{name}'): SIZES[name]=os.path.getsize(f'files/{name}'); save_sizes()
        except Exception as e: print('download failed',e,flush=True)
    asyncio.create_task(dl())
app.run()
