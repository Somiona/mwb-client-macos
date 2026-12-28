using System.Diagnostics;
using System.IO.Compression;
using System.Net;
using System.Net.Sockets;
using System.Text;
using MouseWithoutBorders.Core;

// Compile the actual PowerToys stream, key derivation and DATA layout into this loopback peer.
int port = Random.Shared.Next(20000, 28000);
using var messages = new TcpListener(IPAddress.Loopback, port + 1);
using var clipboard = new TcpListener(IPAddress.Loopback, port);
messages.Start();
clipboard.Start();
Encryption.MyKey = Encryption.CreateRandomKey();
uint magic = Encryption.Get24BitHash(Encryption.MyKey);
using var client = Process.Start(new ProcessStartInfo(args[0], port.ToString()) {
    UseShellExecute = false, RedirectStandardInput = true
});
client.StandardInput.WriteLine(Encryption.MyKey);
client.StandardInput.Close();
using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(25));
using var kill = timeout.Token.Register(() => { if (!client.HasExited) client.Kill(); });
using var socket = await messages.AcceptSocketAsync(timeout.Token);
socket.ReceiveTimeout = 10000;
using var outbound = AuthenticatedStream.Open(socket, false, false);
var channel = outbound;

const ID server = (ID)52301;
int serial = 100;
void Send(DATA packet)
{
    packet.Id = ++serial;
    packet.Src = server;
    var data = packet.Bytes;
    data[2] = (byte)(magic >> 16);
    data[3] = (byte)(magic >> 24);
    data[1] = (byte)data[2..32].Sum(b => b);
    // A DATA frame may straddle authenticated records.
    channel.Write(data.AsSpan(0, 13));
    channel.Write(data.AsSpan(13));
}

DATA Read()
{
    var data = new byte[64];
    channel.ReadExactly(data, 0, 32);
    if (data[1] != (byte)data[2..32].Sum(b => b) ||
        data[2] != (byte)(magic >> 16) || data[3] != (byte)(magic >> 24))
        throw new InvalidDataException("Invalid checksum or magic");
    data[1] = data[2] = data[3] = 0;
    if (new DATA(data).IsBigPackage) channel.ReadExactly(data, 32, 32);
    return new DATA(data);
}

Send(new DATA { Type = PackageType.Handshake, MachineName = "WINDOWS" });
var mac = Read();
if (mac.Type != PackageType.Handshake || mac.MachineName != "MAC" || mac.Src is ID.NONE or ID.ALL)
    throw new InvalidDataException("No Mac identification");
Console.WriteLine("PASS  PowerToys authenticated identification");

Send(new DATA { Type = PackageType.Keyboard, Des = (ID)456, Kd = new KEYBDDATA { wVk = 0x41 } });
Send(new DATA { Type = PackageType.Keyboard, Des = mac.Src, Kd = new KEYBDDATA { wVk = 0x42 } });
var body = "TXT" + string.Concat(Enumerable.Repeat("你好🌏", 25000)) + "{4CFF57F7-BEDD-43d5-AE8F-27A61E886F2F}";
using var memory = new MemoryStream();
using (var zip = new DeflateStream(memory, CompressionMode.Compress, true))
    zip.Write(Encoding.Unicode.GetBytes(body));
foreach (var chunk in memory.GetBuffer().Chunk(48))
{
    byte[] raw = new byte[64];
    chunk.CopyTo(raw, 16);
    Send(new DATA(raw) { Type = PackageType.ClipboardText, Des = ID.ALL });
}
Send(new DATA { Type = PackageType.ClipboardDataEnd, Des = ID.ALL });
Send(new DATA { Type = PackageType.Clipboard, Des = ID.ALL, MachineName = "WINDOWS" });
Send(new DATA { Type = PackageType.MachineSwitched, Des = mac.Src });
bool gotControl = false;
while (true)
{
    var packet = Read();
    if (packet.Type == PackageType.Keyboard)
        gotControl = packet.Des == server && packet.Src == mac.Src && packet.Kd.wVk == 0xA2;
    if (packet.Type == PackageType.MachineSwitched && packet.Des == server) break;
}
if (!gotControl) throw new InvalidDataException("Missing targeted Control key");
Console.WriteLine("PASS  Directed keyboard, fragmented DATA and multilingual DEFLATE");

async Task SendFile(bool complete)
{
    using var transfer = await clipboard.AcceptSocketAsync(timeout.Token);
    transfer.ReceiveTimeout = 10000;
    using var bulk = AuthenticatedStream.Open(transfer, false, true);
    bulk.Write(new DATA { Type = PackageType.Clipboard, Src = server, MachineName = "WINDOWS" }.Bytes);
    var identification = new byte[64];
    bulk.ReadExactly(identification);
    var request = new DATA(identification);
    if (request.Type != PackageType.Clipboard || request.Src != mac.Src || request.MachineName != mac.MachineName)
        throw new InvalidDataException("Unexpected clipboard identity");
    if (bulk.ReadByte() != -1) throw new InvalidDataException("Missing request end marker");
    var payload = Enumerable.Range(0, 1048577).Select(i => (byte)i).ToArray();
    var header = new byte[1024];
    Encoding.Unicode.GetBytes($"{payload.Length}*C:\\files\\image-中文.bin").CopyTo(header, 0);
    bulk.Write(header);
    bulk.Write(payload);
    if (complete) bulk.CompleteWriting();
}

// A TCP close after the final data byte is still an incomplete file.
await SendFile(false);
var retry = Read();
if (retry.Type != PackageType.Keyboard || retry.Kd.wVk != 0x43)
    throw new InvalidDataException("The client did not reject the incomplete transfer");
Console.WriteLine("PASS  Unfinished file discarded before publication");
Send(new DATA { Type = PackageType.Clipboard, Des = ID.ALL, MachineName = "WINDOWS" });
Send(new DATA { Type = PackageType.MachineSwitched, Des = mac.Src });
await SendFile(true);
var offer = Read();
if (offer.Type != PackageType.ClipboardDragDrop || offer.Src != mac.Src || offer.Des != ID.ALL)
    throw new InvalidDataException("The received file was not offered for a drag");
var destination = Read();
if (destination.Type != PackageType.ClipboardDragDropOperation || destination.Des != server)
    throw new InvalidDataException("Unexpected drop target");
Console.WriteLine("PASS  Clipboard identity, streamed file, authenticated end and exact contents");

// Open a second connection as Windows would after learning the Mac's address.
using var reverse = new TcpClient();
await reverse.ConnectAsync(IPAddress.Loopback, port + 3, timeout.Token);
reverse.ReceiveTimeout = 10000;
using var inbound = AuthenticatedStream.Open(reverse.Client, true, false);
channel = inbound;
Send(new DATA { Type = PackageType.Handshake, MachineName = "WINDOWS" });
var host = Read();
if (host.Type != PackageType.Handshake || host.Src != mac.Src || host.MachineName != mac.MachineName)
    throw new InvalidDataException("Mac host identity changed");
Console.WriteLine("PASS  Windows initiated a connection to the Mac host");

using var pull = new TcpClient();
await pull.ConnectAsync(IPAddress.Loopback, port + 2, timeout.Token);
pull.ReceiveTimeout = 10000;
using var incoming = AuthenticatedStream.Open(pull.Client, true, true);
incoming.Write(new DATA {
    Type = PackageType.Clipboard, Src = server, MachineName = "WINDOWS", PostAction = ClipboardPostAction.Desktop
}.Bytes);
var response = new byte[64];
incoming.ReadExactly(response);
var sender = new DATA(response);
if (sender.Type != PackageType.Clipboard || sender.Src != mac.Src || sender.MachineName != mac.MachineName)
    throw new InvalidDataException("Unexpected source of the dropped file");
incoming.CompleteWriting();
var metadata = new byte[1024];
incoming.ReadExactly(metadata);
var fields = Encoding.Unicode.GetString(metadata).TrimEnd('\0').Split('*');
if (fields[0] != "1048577" || !fields[1].EndsWith(@"\image-中文.bin", StringComparison.Ordinal))
    throw new InvalidDataException("Incorrect Windows file name or length");
var received = new byte[1048577];
incoming.ReadExactly(received);
if (received.Where((b, i) => b != (byte)i).Any() || incoming.ReadByte() != -1)
    throw new InvalidDataException("Incorrect file data or missing end marker");
Console.WriteLine("PASS  Windows pulled a dropped file from the Mac and verified every byte");
channel = outbound;
DATA keyUp;
do { keyUp = Read(); } while (keyUp.Type != PackageType.Keyboard);
if (keyUp.Kd.wVk != 0xA2 || (keyUp.Kd.dwFlags & 0x80) == 0)
    throw new InvalidDataException("Missing Control release");
channel = inbound;
Send(new DATA { Type = PackageType.ByeBye, Des = ID.ALL });
await client.WaitForExitAsync(timeout.Token);
if (client.ExitCode != 0) throw new InvalidDataException("Mac transfer failed");
Console.WriteLine("PASS  A single ByeBye disconnected both directions of the paired session");

// The referenced classes also use these Windows-only application services.
namespace MouseWithoutBorders.Core
{
    internal static class Logger { internal static void LogDebug(string _) {} }
    internal static class Common
    {
        internal static byte[] GetBytes(string value) => Encoding.ASCII.GetBytes(value);
        internal static string GetString(byte[] value) => Encoding.ASCII.GetString(value);
    }
}
namespace MouseWithoutBorders.Class
{
    internal static class PairingKeyCodec { internal static bool IsEncryptedValue(string s) => s.StartsWith("mwb-dpapi:"); }
}
