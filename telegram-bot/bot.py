import os, threading
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
os.makedirs('files',exist_ok=True)
threading.Thread(target=lambda: ThreadingHTTPServer(('0.0.0.0',int(os.environ.get('PORT',8080))),lambda *a: SimpleHTTPRequestHandler(*a,directory='files')).serve_forever(),daemon=True).start()
from pyrogram import Client, filters
app=Client('bot',api_id=int(os.environ['API_ID']),api_hash=os.environ['API_HASH'],bot_token=os.environ['BOT_TOKEN'])
@app.on_message(filters.document|filters.video|filters.audio|filters.photo)
async def h(c,m):
    path=await m.download(file_name='files/')
    name=os.path.basename(path)
    domain=os.environ.get('RAILWAY_PUBLIC_DOMAIN','')
    await m.reply_text(f'下载链接：https://{domain}/{name}' if domain else f'已收到 {name}')
app.run()
