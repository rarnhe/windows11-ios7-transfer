import {openAlbum} from '../browsing/open-album';
declare function galleryAddress():string;
declare function galleryOpen(url:string):void;
declare function galleryReport(message:string):void;
export function run():void {openAlbum({address:galleryAddress,open:galleryOpen,report:galleryReport})}
