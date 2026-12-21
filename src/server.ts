'use strict';
const http=require('node:http'),fs=require('node:fs'),path=require('node:path');
const crypto=require('node:crypto'),{pipeline}=require('node:stream'),os=require('node:os');
const {ZipFile}=require('yazl'),QR=require('qrcode');
const {config,state,wifi,list,image}=require('./../photos/photos');
const esc=s=>String(s).replace(/[<>&"]/g,c=>({'<':'&lt;','>':'&gt;','&':'&amp;','"':'&quot;'}[c]));
const txt=(code,res,data='',type='text/plain; charset=utf-8')=>{
 res.writeHead(code,{'Content-Type':type,'Content-Length':Buffer.byteLength(data)});res.end(data);
};
const html='text/html; charset=utf-8';
const keyfile=path.join(state,'access');
function key(){
 if(!fs.existsSync(keyfile))fs.writeFileSync(keyfile,crypto.randomBytes(18).toString('base64url'),{flag:'wx',mode:0o600});
 const k=fs.readFileSync(keyfile,'utf8').trim();
 if(!/^[\w-]{24}$/.test(k))throw Error('invalid access file');
 return k;
}
function build(nic,token,port=config.port){
 const host=nic.address+':'+port;
 const base='/'+token+'/';
 const group=new netBlock(nic);
 const attempts=new Map();
 const pin=String(crypto.randomInt(10000000,100000000));
 const login=fs.readFileSync(path.join(__dirname,'..','assets','login.html'),'utf8');
 const template=fs.readFileSync(path.join(__dirname,'..','assets','album.html'),'utf8');
 let photos=new Map(),busy=false;
 function refresh(){
  const arr=list();
  photos=new Map(arr.map(p=>[p.id,p]));
  return arr;
 }
 refresh();
 const server=http.createServer(async(req,res)=>{
  try{
   res.setHeader('X-Content-Type-Options','nosniff');
   res.setHeader('Referrer-Policy','no-referrer');
   res.setHeader('X-Frame-Options','DENY');
   res.setHeader('Content-Security-Policy',"default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:; object-src 'none'; base-uri 'none'; frame-ancestors 'none'");
   res.setHeader('Cache-Control','private, no-store');
   if(req.headers.host!==(port?host:nic.address+':'+server.address().port)||!group.allows(req.socket.remoteAddress))return txt(403,res);
   if(req.method==='POST'&&req.url==='/enter'){
    if(req.headers.origin&&req.headers.origin!=='http://'+host)return txt(403,res);
    const ip=req.socket.remoteAddress, now=Date.now();
    const recent=(attempts.get(ip)||[]).filter(t=>now-t<120000);
    if(recent.length>=5)return txt(429,res,login.replace('@@ERROR@@','请过两分钟再试。'),html);
    recent.push(now);attempts.set(ip,recent);
    if(!Number(req.headers['content-length'])||Number(req.headers['content-length'])>40)return txt(400,res);
    let body='';
    for await(const chunk of req){body+=chunk;if(body.length>40)return txt(400,res)}
    if(body!=='pin='+pin)return txt(403,res,login.replace('@@ERROR@@','访问码不正确，请查看电脑上的访问卡。'),html);
    attempts.delete(ip);res.writeHead(303,{Location:base});res.end();return;
   }
   if(!['GET','HEAD'].includes(req.method))return txt(405,res);
   const route=req.url.split('?')[0];
   if(route==='/')return txt(200,res,login.replace('@@ERROR@@',''),html);
   if(!route.startsWith(base))return txt(404,res);
   const part=route.slice(base.length);
   if(!part){
    const arr=refresh();
    const data=arr.map(({id,name,folder})=>[id,name,folder]);
    const json=JSON.stringify(data).replace(/[<>&\u2028\u2029]/g,c=>'\\u'+c.charCodeAt(0).toString(16).padStart(4,'0'));
    return txt(200,res,template.replaceAll('@@TITLE@@',()=>esc(config.title)).replace('@@LIST@@',()=>json),html);
   }
   if(part==='album.zip'){
    if(busy)return txt(429,res,'请稍后再试');
    const arr=refresh();
    if(!arr.length)return txt(404,res);
    res.setHeader('Content-Type','application/zip');
    res.setHeader('Content-Disposition',"attachment; filename=album.zip; filename*=UTF-8''"+encodeURIComponent(path.basename(config.source))+'.zip');
    if(req.method==='HEAD')return res.end();
    busy=true;
    const z=new ZipFile();
    z.on('error',err=>z.outputStream.destroy(err));
    pipeline(z.outputStream,res,()=>{busy=false});
    for(const p of arr)z.addFile(p.full,path.basename(config.source)+'/'+p.name,{compress:false});
    z.end();
    return;
   }
   const m=/^(thumb|view|original)\/([0-9a-f]{24})$/.exec(part);
   const p=m&&photos.get(m[2]);
   if(!p||fs.realpathSync(p.full)!==p.full)return txt(404,res);
   const original=m[1]==='original';
   const file=original?p.full:await image(p,m[1]);
   if(original)res.setHeader('Content-Disposition',"attachment; filename=photo"+path.extname(p.name)+"; filename*=UTF-8''"+encodeURIComponent(path.basename(p.name)));
   else res.setHeader('Cache-Control','private, max-age=1800');
   res.writeHead(200,{'Content-Type':original?'application/octet-stream':'image/jpeg','Content-Length':fs.statSync(file).size});
   if(req.method==='HEAD')return res.end();
   pipeline(fs.createReadStream(file),res,()=>{});
  }catch(e){if(!res.headersSent)txt(500,res,'此图片暂时无法读取');else res.destroy()}
 });
 server.maxConnections=18;
 server.requestTimeout=15000;
 server.headersTimeout=10000;
 return {server,pin,url:'http://'+host+base};
}
function netBlock(nic){
 const mask=a=>a.split('.').map((v,i)=>Number(v)&Number(nic.netmask.split('.')[i])).join('.');
 this.allows=ip=>ip&&mask(ip)===mask(nic.address);
}
async function start(){
 const nic=wifi();
 const {server,pin,url}=build(nic,key());
 await new Promise((resolve,reject)=>{server.once('error',reject);server.listen(config.port,nic.address,resolve)});
 const png=await QR.toDataURL(url,{width:300,margin:2});
 const panel='<!doctype html><html lang="zh"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>iPad 相册 · 局域网</title><style>body{background:#efece4;color:#173934;font:17px/1.65 "Microsoft YaHei",sans-serif;margin:5vh 6vw}main{margin:auto;max-width:680px;text-align:center;background:#fff;padding:32px;border-radius:18px}h1{font-size:30px}a{color:#13675a;word-break:break-all}small{color:#626661}img{max-width:90%}</style><main><small>本机访问卡　/　只读相册</small><h1>'+esc(config.title)+'</h1><p>iPad 与电脑连接同一 Wi-Fi，在 Safari 中打开</p><h2>http://'+nic.address+':'+config.port+'</h2><h2>访问码　'+pin+'</h2><p>也可扫码或点击专属链接。</p><img src="'+png+'" alt="相册二维码"><p><a href="'+url+'">'+url+'</a></p><small>仅在可信网络使用。持有链接的同网段设备可浏览和下载原图。<br>电脑休眠或相册服务停止后，链接将不可用。</small></main></html>';
 fs.writeFileSync(path.join(state,'open.html'),panel);
 const pid=path.join(state,'server.pid');
 fs.writeFileSync(pid,String(process.pid));
 const marker=path.join(state,'stop');setInterval(()=>{if(fs.existsSync(marker)&&fs.readFileSync(marker,'utf8')===String(process.pid)){fs.unlinkSync(marker);server.close();server.closeAllConnections();process.exit(0)}},500).unref();
 console.log('Gallery ready',nic.address,config.port,list().length);
 process.on('exit',()=>{if(fs.existsSync(pid)&&fs.readFileSync(pid,'utf8')===String(process.pid))fs.unlinkSync(pid)});
}
module.exports={build,key};
if(require.main===module)start().catch(err=>{console.error(err.message);process.exit(1)});
