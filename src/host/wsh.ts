import {openAlbum} from '../browsing/open-album';
declare const WScript:{Arguments:{length:number;Item(index:number):string};Echo(message:string):void;Quit(code:number):void};
declare class ActiveXObject {constructor(name:string);ShellExecute(url:string):void}
export function run():void {openAlbum({address:()=>WScript.Arguments.length?WScript.Arguments.Item(0):'',open:url=>new ActiveXObject('Shell.Application').ShellExecute(url),report:message=>{WScript.Echo(message);WScript.Quit(2)}})}
