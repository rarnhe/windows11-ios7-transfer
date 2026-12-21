const fs=require('fs'),path=require('path');
const files={photos:'src/photos/photos',control:'src/browsing/control',server:'src/browsing/server',pair:'src/transfer/pair',sync:'src/transfer/sync',test:'tests/gallery','test-sync':'tests/transfer'};
for(const [old,dst] of Object.entries(files)){
let s=fs.readFileSync(old+'.js','utf8');
s=s.replaceAll("require('./config.json')","JSON.parse(fs.readFileSync(path.join(__dirname,'..','config.json'),'utf8'))").replaceAll("path.join(__dirname,'state')","path.join(__dirname,'..','state')").replace(/path.join\(__dirname,'(album|login).html'\)/g,"path.join(__dirname,'..','assets','$1.html')");
s=s.replace(/require\('\.\/([\w-]+)'\)/g,(m,k)=>files[k]?"require('./"+path.relative(path.dirname(dst),files[k]).replaceAll('\\','/')+"')":m);
fs.mkdirSync(path.dirname(dst),{recursive:true});fs.writeFileSync(dst+'.ts',s);
}
fs.mkdirSync('assets',{recursive:true});for(const f of ['login.html','album.html'])fs.copyFileSync(f,'assets/'+f);
