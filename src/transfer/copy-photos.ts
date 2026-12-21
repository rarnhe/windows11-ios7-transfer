import type {Destination,LocalFiles,PhotoSource} from './copy-ports';
export async function copyPhotos(api:Destination, local:LocalFiles, photos:PhotoSource[], album:string, log:(line:string)=>void){
 const dirs=new Set(),result={copied:0,skipped:0};
 async function stat(file){
  try{return await api.stat(file)}catch(e){if(e.code===2||e.code==='ENOENT')return null;throw e}
 }
 for(const p of photos){
  const chain=[album,...p.name.split('/')];
  if(chain.some(s=>!s||s==='.'||s==='..'||s.includes('\\')))throw Error('Invalid name');
  let filename=chain.pop(),dir='/Pictures';
  for(const sub of chain){
   dir+='/'+sub;
   if(dirs.has(dir))continue;
   const s=await stat(dir);
   if(s&&!s.isDirectory())throw Error('Not a directory: '+dir);
   if(!s)await api.mkdir(dir);
   dirs.add(dir);
  }
  const hash=await local.hash(p.full);
  let dest=dir+'/'+filename;
  let old=await stat(dest);
  const same=async()=>old&&old.isFile()&&old.size===p.size&&await api.hash(dest)===hash;
  if(old&&!(await same())){
   const x=local.splitName(filename);
   dest=dir+'/'+x.name+'-'+hash.slice(0,12)+x.ext;
   old=await stat(dest);
   if(old&&!(await same()))throw Error('目标同名，已停止以保护文件 '+dest);
  }
  if(old){result.skipped++;log('相同，跳过 '+dest);continue}
  const tmp=dir+'/.upload-'+local.temporaryName();
  try{
   await api.write(p.full,tmp);
   if(await api.hash(tmp)!==hash)throw Error('SHA-256 校验失败 '+dest);
   await api.rename(tmp,dest);
   result.copied++;log('已校验 '+dest);
  }catch(e){await api.remove(tmp).catch(()=>{});throw e}
 }
 return result;
}
