'use strict';
const {state,wifi,config}=require('./../photos/photos');
const {key}=require('./server');
const {spawn}=require('node:child_process'), fs=require('node:fs'),path=require('node:path');
const {setTimeout:wait}=require('node:timers/promises');
const marker=path.join(state,'stop');
const pid=path.join(state,'server.pid');
const open=path.join(state,'open.html');
async function isUp(){
 try{
  const url='http://'+wifi().address+':'+config.port+'/'+key()+'/';
  if(!fs.existsSync(open)||!fs.readFileSync(open,'utf8').includes(url))return false;
  return (await fetch(url,{method:'HEAD',signal:AbortSignal.timeout(1000)})).ok;
 }catch{return false}
}
(async()=>{
 if(process.argv[2]==='stop'){
  if(!fs.existsSync(pid))return;
  const p=fs.readFileSync(pid,'utf8');
  fs.writeFileSync(marker,p);
  for(let i=0;i<20;i++){if(!fs.existsSync(pid))return;await wait(200)}
  throw Error('Stop not confirmed. Check state/server.log');
 }
 if(await isUp())return;
 if(fs.existsSync(marker))fs.unlinkSync(marker);
 const fd=fs.openSync(path.join(state,'server.log'),'a');
 const child=spawn(process.execPath,[path.join(__dirname,'server.js')],{cwd:__dirname,detached:true,windowsHide:true,stdio:['ignore',fd,fd]});
 child.unref();fs.closeSync(fd);
 for(let i=0;i<25;i++){await wait(240);if(await isUp()){console.log('Ready');return}}
 throw Error('Start failed. Check state/server.log and WLAN');
})().catch(e=>{console.error(e.message);process.exitCode=1});
