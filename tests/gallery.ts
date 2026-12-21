'use strict';
const {wifi,config,list,image}=require('./../src/photos/photos'), {key,build}=require('./../src/browsing/server');
const vm=require('node:vm'), fs=require('node:fs'), crypto=require('node:crypto');
const sharp=require('sharp'), yauzl=require('yauzl'),path=require('node:path');
const assert=require('node:assert/strict'),{promisify}=require('node:util');
let base:string,url:string;
async function data(u){
 const r=await fetch(u);assert.equal(r.status,200);return Buffer.from(await r.arrayBuffer())
}
async function hash(stream){
 const h=crypto.createHash('sha256');
 for await(const chunk of stream)h.update(chunk);
 return h.digest('hex')
}
(async()=>{
 const {server}=build({address:'127.0.0.1',netmask:'255.255.255.255'},key(),0);
 await new Promise<void>(ok=>server.listen(0,'127.0.0.1',ok));
 base='http://127.0.0.1:'+server.address().port+'/';url=base+key()+'/';
 try{
 const photos=list();
 assert(photos.length>0);
 assert.equal((await fetch(base+'wrong/')).status,404);
 assert.equal((await fetch(url,{method:'POST'})).status,405);
 assert.equal((await fetch(url+'config.json')).status,404);
 const page=(await data(url)).toString();
 new vm.Script(page.match(/<script>([\s\S]*?)<\/script>/)[1]);
 const map=new Map();
 for(const p of photos){
  assert(page.includes(p.id));
  for(const kind of ['thumb','view']){
   const b=await data(url+kind+'/'+p.id), meta=await sharp(b).metadata();
   assert(meta.format==='jpeg'&&!meta.exif&&Math.max(meta.width,meta.height)<=(kind==='thumb'?440:2048));
  }
  map.set(path.basename(config.source)+'/'+p.name,await hash(fs.createReadStream(p.full)));
 }
 console.log('Access restrictions + JS OK. Verified previews:',photos.length*2);
 const bytes=await data(url+'album.zip');
 const z=await promisify(yauzl.fromBuffer)(bytes,{lazyEntries:true});
 await new Promise((resolve,reject)=>{
  z.on('error',reject);z.on('end',resolve);
  z.on('entry',async e=>{
   try{
    const s=await promisify(z.openReadStream.bind(z))(e);
    assert.equal(await hash(s),map.get(e.fileName));
    map.delete(e.fileName);z.readEntry()
   }catch(err){reject(err)}
  });
  z.readEntry()
 });
 assert.equal(map.size,0);
 console.log('ZIP exact SHA-256 match:',photos.length,'files, archive bytes:',bytes.length);
}finally{server.closeAllConnections();server.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
