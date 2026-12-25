import os, threading, re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote
os.makedirs('files',exist_ok=True)
class H(BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def do_HEAD(self): self.serve(True)
    def do_GET(self): self.serve(False)
    def serve(self,head):
        name=os.path.basename(unquote(self.path.split('?')[0]))
        p=os.path.join('files',name)
        if not name or not os.path.isfile(p):
            self.send_response(404);self.send_header('Content-Length','0');self.end_headers();return
        size=os.path.getsize(p); start,end=0,size-1
        m=re.match(r'bytes=(\d*)-(\d*)',self.headers.get('Range',''))
        if m:
            if m.group(1): start=int(m.group(1))
            if m.group(2): end=min(int(m.group(2)),size-1)
            if not m.group(1) and m.group(2): start=max(0,size-int(m.group(2)))
            self.send_response(206);self.send_header('Content-Range',f'bytes {start}-{end}/{size}')
        else: self.send_response(200)
        self.send_header('Content-Length',str(end-start+1));self.send_header('Accept-Ranges','bytes');self.end_headers()
        if head: return
        with open(p,'rb') as f:
            f.seek(start);left=end-start+1
            while left>0:
                d=f.read(min(1048576,left))
                if not d: break
                self.wfile.write(d);left-=len(d)
    def log_message(self,*a): pass
threading.Thread(target=lambda: ThreadingHTTPServer(('0.0.0.0',int(os.environ.get('PORT',8080))),H).serve_forever(),daemon=True).start()
from pyrogram import Client, filters
app=Client('bot',api_id=int(os.environ['API_ID']),api_hash=os.environ['API_HASH'],bot_token=os.environ['BOT_TOKEN'])
@app.on_message(filters.document|filters.video|filters.audio|filters.photo)
async def h(c,m):
    path=await m.download(file_name='files/')
    name=os.path.basename(path)
    domain=os.environ.get('RAILWAY_PUBLIC_DOMAIN','')
    await m.reply_text(f'下载链接：https://{domain}/{name}' if domain else f'已收到 {name}')
app.run()
