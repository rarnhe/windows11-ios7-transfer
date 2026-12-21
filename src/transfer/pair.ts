'use strict';
// SFTP 客户端配对。仅写入本机，绝不自动信任联网取到的公钥。
const path=require('node:path'),fs=require('node:fs'),crypto=require('node:crypto'),net=require('node:net');
const {utils}=require('ssh2');
const {state,wifi}=require('./../photos/photos');
const box=path.join(process.env.LOCALAPPDATA,'iPadGallery');
const pem=path.join(box,'client.key');
function clientKey(dir=box){
 const file=path.join(dir,'client.key');
 fs.mkdirSync(dir,{recursive:true,mode:0o700});
 if(!fs.existsSync(file)){
  const k=utils.generateKeyPairSync('ed25519');
  fs.writeFileSync(file,k.private,{mode:0o600,flag:'wx'});
 }
 const parsed=utils.parseKey(fs.readFileSync(file));
 if(parsed instanceof Error||parsed.type!=='ssh-ed25519'||!parsed.isPrivateKey())throw Error('客户端密钥不可用');
 const text=parsed.type+' '+parsed.getPublicSSH().toString('base64')+' iPadGallery\n';
 fs.writeFileSync(file+'.pub',text);
 return file+'.pub';
}
function device(host,port,text,lan){
 const network=v=>v.split('.').map((s,i)=>Number(s)&Number(lan.netmask.split('.')[i])).join('.');
 if(!net.isIPv4(host)||host===lan.address||network(host)!==network(lan.address))throw Error('请输入同一局域网中的 iPad IPv4 地址');
 if(!Number.isInteger(port)||port<1||port>65535)throw Error('端口无效');
 if(!/^ssh-ed25519 [A-Za-z0-9+/=]+(?:[ \t].*)?$/.test(text.trim()))throw Error('需要 iPad 的 Ed25519 主机公钥文件 .pub');
 const k=utils.parseKey(text.trim());
 if(k instanceof Error||k.isPrivateKey()||k.type!=='ssh-ed25519')throw Error('无效的主机公钥');
 return {host,port,pc:lan.address,hostKey:k.getPublicSSH().toString('base64')};
}
async function pair(){
 const [op,host,keypath,port='2222']=process.argv.slice(2);
 if(op==='init'){console.log('本机公钥文件：'+clientKey());return}
 if(op!=='verify'||!host||!keypath)throw Error('请先运行 pair.js init，再运行 pair.js verify <iPad-IP> <iPad主机公钥.pub> [端口]');
 if(!fs.existsSync(pem))throw Error('请先运行 pair.js init');
 const target=device(host,Number(port),fs.readFileSync(keypath,'utf8'),wifi());
 const {connect,remoteAPI}=require('./sync');
 const link=await connect(target,fs.readFileSync(pem));
 try{
  const root=await remoteAPI(link.sftp).stat('/Pictures');
  if(!root.isDirectory())throw Error('/Pictures 不可用');
  fs.writeFileSync(path.join(state,'device.json'),JSON.stringify(target,null,2));
  console.log('SFTP 已验证。主机指纹 SHA256:'+crypto.createHash('sha256').update(Buffer.from(target.hostKey,'base64')).digest('base64').replace(/=+$/,''));
 }finally{link.close()}
}
module.exports={clientKey,device};
if(require.main===module)pair().catch(e=>{console.error(e.message);process.exitCode=1});
