import type {SFTPWrapper} from 'ssh2';
import type {Destination,PhotoSource} from './copy-ports';
import {copyPhotos} from './copy-photos';
'use strict';
const {Client}=require('ssh2');
const {list,wifi,config,state}=require('./../photos/photos');
const fs=require('node:fs'), path=require('node:path'),crypto=require('node:crypto');
const {promisify}=require('node:util'), {pipeline}=require('node:stream/promises');
const box=path.join(process.env.LOCALAPPDATA,'iPadGallery');
const settings=path.join(state,'device.json');
async function digest(stream){
 const h=crypto.createHash('sha256');
 for await(const b of stream)h.update(b);
 return h.digest('hex');
}
async function connect(target,privateKey){
 return new Promise<{sftp:SFTPWrapper;close():void}>((resolve,reject)=>{
  const c=new Client();
  c.once('error',reject).once('ready',()=>{
   c.sftp((err,sftp)=>{
    if(err){c.end();return reject(err)}
    resolve({sftp,close:()=>c.end()});
   });
  });
  c.connect({host:target.host,port:target.port,username:'mobile',privateKey,
    hostVerifier:key=>key.toString('base64')===target.hostKey,
    readyTimeout:10000,keepaliveInterval:10000,keepaliveCountMax:3});
 });
}
function remoteAPI(sftp){
 const call=name=>promisify(sftp[name].bind(sftp));
 return {stat:call('lstat'),mkdir:call('mkdir'),rename:call('rename'),remove:call('unlink'),
  hash:name=>digest(sftp.createReadStream(name)),
  write:(local,remote)=>pipeline(fs.createReadStream(local),sftp.createWriteStream(remote,{flags:'wx',mode:0o644}))};
}
function transfer(api:Destination, photos:PhotoSource[], album:string, log=console.log){return copyPhotos(api,{hash:p=>digest(fs.createReadStream(p)),temporaryName:()=>crypto.randomBytes(10).toString('hex'),splitName:p=>path.posix.parse(p)},photos,album,log)}
async function main(){
 if(!fs.existsSync(settings))throw Error('尚未完成 iPad SFTP 配对。请先看 README.md。');
 const target=JSON.parse(fs.readFileSync(settings));
 const nic=wifi();
 if(nic.address!==target.pc)throw Error('局域网地址变化，已暂停。请检查配对配置。');
 if(!fs.existsSync(path.join(box,'client.key')))throw Error('找不到本机密钥');
 require('./pair').device(target.host,target.port,'ssh-ed25519 '+target.hostKey,nic);
 const link=await connect(target,fs.readFileSync(path.join(box,'client.key')));
 try{
  const r=await transfer(remoteAPI(link.sftp),list(),path.basename(config.source));
  console.log('完成，已传输 '+r.copied+' 张，相同跳过 '+r.skipped+' 张。');
 }finally{link.close()}
}
module.exports={transfer,digest,connect,remoteAPI};
if(require.main===module)main().catch(e=>{console.error(e.message);process.exitCode=1});
