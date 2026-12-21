'use strict';
const fs=require('node:fs'), path=require('node:path'), crypto=require('node:crypto');
const os=require('node:os'), sharp=require('sharp');
const config=JSON.parse(fs.readFileSync(process.env.GALLERY_CONFIG || path.join(__dirname,'..','config.json'),'utf8'));
const state=process.env.GALLERY_STATE || path.join(__dirname,'..','state');
fs.mkdirSync(state,{recursive:true});
function wifi(){
 const device=os.networkInterfaces()[config.adapter]?.find(n=>n.family==='IPv4'&&!n.internal&&/^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)/.test(n.address));
 if(!device) throw Error('未连接到指定的局域网，请检查 config.json 的 adapter');
 return device;
}
function list(root=config.source){
 root=fs.realpathSync(root);
 const photos=[];
 function visit(dir){
  for(const f of fs.readdirSync(dir,{withFileTypes:true})){
   if(f.name.startsWith('.')||f.isSymbolicLink())continue;
   const full=path.join(dir,f.name);
   const rel=path.relative(root,fs.realpathSync(full));
   if(rel.startsWith('..')||path.isAbsolute(rel))continue;
   if(f.isDirectory()){visit(full);continue}
   if(!f.isFile()||!/\.(jpe?g|png|webp|avif|tiff?)$/i.test(f.name))continue;
   const {size,mtimeMs}=fs.statSync(full);
   const name=rel.split(path.sep).join('/');
   const id=crypto.createHash('sha256').update(JSON.stringify([name,size,mtimeMs])).digest('hex').slice(0,24);
   photos.push({id,full,name,size,folder:path.posix.dirname(name)});
  }
 }
 visit(root);
 return photos.sort((a,b)=>a.name.localeCompare(b.name,'zh-CN',{numeric:true}));
}
const active=new Map();
sharp.cache({memory:48,files:0,items:30});
sharp.concurrency(2);
let tail=Promise.resolve();
function image(item,kind){
 const dest=path.join(state,kind+'-'+item.id+'.jpg');
 if(fs.existsSync(dest))return Promise.resolve(dest);
 if(active.has(dest))return active.get(dest);
 const work=tail.then(async()=>{
  const tiny=kind==='thumb';
  await sharp(item.full).autoOrient().resize(tiny?440:2048,tiny?330:2048,{fit:tiny?'cover':'inside',withoutEnlargement:true}).flatten({background:'#fff'}).jpeg({quality:tiny?80:90,mozjpeg:false}).toFile(dest+'.tmp');
  fs.renameSync(dest+'.tmp',dest);
  return dest;
 }).finally(()=>active.delete(dest));
 tail=work.catch(()=>{});
 active.set(dest,work);
 return work;
}
module.exports={config,state,wifi,list,image};
if(require.main===module)(async()=>{
 const items=list();
 for(const kind of ['thumb','view'])for(const p of items)await image(p,kind);
 console.log('Prepared',items.length,'photos',wifi().address);
})();