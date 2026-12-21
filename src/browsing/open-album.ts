export interface AlbumHost { address(): string; open(url: string): void; report(message: string): void }
export function openAlbum(host: AlbumHost): void {
 const url = host.address();
 if (/^https?:\/\/[a-z0-9.-]+(:\d+)?(\/[^\s]*)?$/i.test(url)) host.open(url);
 else host.report('Enter the HTTP or HTTPS gallery URL.');
}
