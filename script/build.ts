import fs from 'node:fs';
import {build} from 'esbuild';
import ts from 'typescript';
import {parse} from 'acorn';
async function compile(){
 const entries={node:'src/host/node.ts',server:'src/browsing/server.ts',control:'src/browsing/control.ts',sync:'src/transfer/sync.ts',pair:'src/transfer/pair.ts',test:'tests/gallery.ts','test-sync':'tests/transfer.ts'};
 await build({entryPoints:entries,outdir:'dist',bundle:true,platform:'node',format:'cjs',packages:'external',target:'node26'});
 for(const [host,name,shim] of [['ios7','ios7','ios7-legacy'],['wsh','cscript','wsh_legacy']]){
 const {outputFiles}=await build({stdin:{contents:"import {run} from './src/host/"+host+"'; GalleryHost.run=run",resolveDir:process.cwd()},bundle:true,format:'iife',write:false,target:'es2015'});
 const code='var GalleryHost = {};\n'+ts.transpile(outputFiles[0].text,{target:ts.ScriptTarget.ES5})+'\n'+fs.readFileSync('src/host/'+shim+'.js','utf8');
 parse(code,{ecmaVersion:5}); fs.writeFileSync('dist/iPadGallery_'+name+'.js',code);
 }
}
compile().catch(e=>{console.error(e);process.exitCode=1});
