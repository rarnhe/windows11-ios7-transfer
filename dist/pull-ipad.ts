// Windows x64, Node >= 22.18. Usage: node pull-ipad.ts "/var/mobile/Media/PhotoData/TransferIPS/*.log"
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';

const source = process.argv[2] ?? '/var/mobile/Media/PhotoData/TransferIPC/*.log';
const dir = posix.dirname(source);
const mask = posix.basename(source);
if (!source.startsWith('/') || source.endsWith('/') || /[*?]/.test(dir) ||
    source.split('/').includes('..') || process.argv.length > 3) {
  throw new Error('请提供一个 iPad 绝对路径，只有文件名可以包含 * 和 ?');
}
const media = '/var/mobile/Media';
const folder = posix.normalize(dir).replace(/^\/private\/var\//, '/var/');
const inMedia = !process.env.AFC2 && (folder === media || folder.startsWith(media + '/'));
const pattern = '^' + Array.from(mask, c => c === '*' ? '.*' : c === '?' ? '.' :
  '\\.^$+()[]{}|'.includes(c) ? '\\' + c : c).join('') + '$';
const bin = process.env.LIBIMOBILEDEVICE_DIR ?? join(process.env.LOCALAPPDATA!,
  'Programs', 'libimobiledevice.1.2.1-r1122-win-x64');
if (!existsSync(join(bin, 'imobiledevice.dll'))) throw new Error('找不到 imobiledevice.dll，请检查 ' + bin);

// Windows PowerShell provides the native DLL bridge without npm dependencies.
const bridge = String.raw`
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Runtime.InteropServices;
using P = System.IntPtr;

public static class Afc {
  const string dll = "imobiledevice.dll";
  [DllImport(dll)] static extern int idevice_new(out P device, string udid);
  [DllImport(dll)] static extern int idevice_free(P device);
  [DllImport(dll)] static extern int lockdownd_client_new_with_handshake(P device, out P client, string label);
  [DllImport(dll)] static extern int lockdownd_client_free(P client);
  [DllImport(dll)] static extern int lockdownd_start_service(P client, string name, out P service);
  [DllImport(dll)] static extern int lockdownd_service_descriptor_free(P service);
  [DllImport(dll)] static extern int afc_client_new(P device, P service, out P client);
  [DllImport(dll)] static extern int afc_client_free(P client);
  [DllImport(dll)] static extern int afc_read_directory(P client, byte[] path, out P list);
  [DllImport(dll)] static extern int afc_dictionary_free(P list);
  [DllImport(dll)] static extern int afc_get_file_info(P client, byte[] path, out P info);
  [DllImport(dll)] static extern int afc_file_open(P client, byte[] path, int mode, out ulong handle);
  [DllImport(dll)] static extern int afc_file_read(P client, ulong handle, [Out] byte[] buffer, uint size, out uint count);
  [DllImport(dll)] static extern int afc_file_close(P client, ulong handle);

  static void Check(int code, string action) {
    if (code != 0) throw new IOException(action + " (code " + code + ")");
  }
  static byte[] PathBytes(string path) { return Encoding.UTF8.GetBytes(path + "\0"); }
  static string Decode(P ptr) {
    int n = 0;
    while (Marshal.ReadByte(ptr,n) != 0) n++;
    byte[] b = new byte[n];
    Marshal.Copy(ptr,b,0,n);
    return Encoding.UTF8.GetString(b);
  }
  static bool IsFile(P client, string remote) {
    P info;
    Check(afc_get_file_info(client,PathBytes(remote),out info),"Stat " + remote);
    try {
      for (int i = 0; ; i += 2 * P.Size) {
        P key = Marshal.ReadIntPtr(info,i);
        if (key == P.Zero) return false;
        if (Decode(key) == "st_ifmt") return Decode(Marshal.ReadIntPtr(info,i + P.Size)) == "S_IFREG";
      }
    } finally { afc_dictionary_free(info); }
  }
  static void Copy(P client, string remote, string name, string output) {
    if (name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 || name.TrimEnd(' ','.') != name ||
        Regex.IsMatch(name, @"^(CON|PRN|AUX|NUL|COM\d|LPT\d)(\.|$)", RegexOptions.IgnoreCase))
      throw new IOException("Invalid Windows filename: " + name);
    string dest = Path.Combine(output,name);
    if (File.Exists(dest)) { Console.WriteLine("Skip existing: " + name); return; }
    string tmp = Path.Combine(output,Guid.NewGuid().ToString("N") + ".part");
    ulong file;
    Check(afc_file_open(client,PathBytes(remote),1,out file),"Open " + remote);
    try {
      using (var stream = new FileStream(tmp,FileMode.CreateNew,FileAccess.Write)) {
        byte[] buffer = new byte[65536];
        while (true) {
          uint count;
          int rc = afc_file_read(client,file,buffer,(uint)buffer.Length,out count);
          if (rc == 14) break; // AFC_E_END_OF_DATA
          Check(rc,"Read " + remote);
          if (count == 0) break;
          stream.Write(buffer,0,(int)count);
        }
      }
      File.Move(tmp,dest);
      Console.WriteLine("Copied: " + name + " (" + new FileInfo(dest).Length + " bytes)");
    } finally {
      afc_file_close(client,file);
      File.Delete(tmp);
    }
  }
  public static void Run(string folder,string pattern,string output,string service) {
    P device = P.Zero, lockdown = P.Zero, desc = P.Zero, client = P.Zero, list = P.Zero;
    try {
      Check(idevice_new(out device,Environment.GetEnvironmentVariable("IPAD_UDID")),"Connect USB device");
      Check(lockdownd_client_new_with_handshake(device,out lockdown,"pull-ipad"),"Unlock iPad and trust PC");
      Check(lockdownd_start_service(lockdown,service,out desc),"Start " + service);
      Check(afc_client_new(device,desc,out client),"Connect AFC");
      Check(afc_read_directory(client,PathBytes(folder),out list),"List " + folder);
      var match = new Regex(pattern,RegexOptions.CultureInvariant,TimeSpan.FromSeconds(1));
      int found = 0;
      for (int i = 0; ; i += P.Size) {
        P ptr = Marshal.ReadIntPtr(list,i);
        if (ptr == P.Zero) break;
        string name = Decode(ptr);
        if (name == "." || name == ".." || !match.IsMatch(name)) continue;
        string remote = folder.TrimEnd('/') + "/" + name;
        if (!IsFile(client,remote)) continue;
        Copy(client,remote,name,output);
        found++;
      }
      if (found == 0) Console.WriteLine("No matching files in " + folder);
    } finally {
      if (list != P.Zero) afc_dictionary_free(list);
      if (client != P.Zero) afc_client_free(client);
      if (desc != P.Zero) lockdownd_service_descriptor_free(desc);
      if (lockdown != P.Zero) lockdownd_client_free(lockdown);
      if (device != P.Zero) idevice_free(device);
    }
  }
}
'@
try { [Afc]::Run($env:REMOTE_DIR,$env:REMOTE_PATTERN,$env:LOCAL_DIR,$env:AFC_SERVICE) }
catch { [Console]::Error.WriteLine($_.Exception.GetBaseException().Message); exit 1 }
`;
const result = spawnSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', bridge], {
  cwd: bin, stdio: 'inherit', windowsHide: true,
  env: { ...process.env, REMOTE_DIR: inMedia ? folder.slice(media.length) || '/' : folder,
    REMOTE_PATTERN: pattern, LOCAL_DIR: process.cwd(),
    AFC_SERVICE: inMedia ? 'com.apple.afc' : 'com.apple.afc2' },
});
if (result.error) throw result.error;
process.exitCode = result.status ?? 1;

