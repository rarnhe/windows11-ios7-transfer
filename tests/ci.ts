import {execFileSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import sharp from 'sharp';
import vm from 'node:vm';
async function run(){
 const temp=fs.mkdtempSync(path.join(os.tmpdir(),'ipad-ci-'));
 try{
 const root=path.join(temp,'旅行');fs.mkdirSync(root);
 await sharp({create:{width:30,height:24,channels:3,background:'blue'}}).jpeg().toFile(path.join(root,'海.jpeg'));
 const config=path.join(temp,'config.json');
 fs.writeFileSync(config,JSON.stringify({source:root,title:'CI',port:0}));
 const env={...process.env,GALLERY_CONFIG:config,GALLERY_STATE:path.join(temp,'state')};
 for(const test of ['test','test-sync'])execFileSync(process.execPath,['dist/'+test+'.js'],{env,stdio:'inherit'});
 let opened='';
 const ctx=vm.createContext({galleryAddress:()=>'http://127.0.0.1:8787/',galleryOpen:(url:string)=>{opened=url},galleryReport:()=>{throw Error('unexpected report')}});
 vm.runInContext(fs.readFileSync('dist/iPadGallery_ios7.js','utf8')+';openGallery();',ctx);
 if(opened!=='http://127.0.0.1:8787/')throw Error('JSC bridge failed');
 if(process.platform==='win32'){
 const {spawnSync}=await import('node:child_process');
 const result=spawnSync('cscript.exe',['//nologo','dist/iPadGallery_cscript.js'],{encoding:'utf8'});
 if(result.status!==2||!result.stdout.includes('HTTP'))throw Error('cscript smoke test failed');
 }
 }finally{fs.rmSync(temp,{recursive:true,force:true})}
}
run().catch(e=>{console.error(e);process.exitCode=1});
