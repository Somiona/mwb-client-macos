using System.Diagnostics;
using System.IO.Compression;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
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
using var client = Process.Start(new ProcessStartInfo(args[0], $"{port} {ReferenceChannel.Mode}") {
    UseShellExecute = false, RedirectStandardInput = true
});
client.StandardInput.WriteLine(Encryption.MyKey);
client.StandardInput.Close();
using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(25));
using var kill = timeout.Token.Register(() => { if (!client.HasExited) client.Kill(); });
using var socket = await messages.AcceptSocketAsync(timeout.Token);
socket.ReceiveTimeout = 10000;
using var outbound = new ReferenceChannel(socket, false, false);
var channel = outbound;

const ID server = (ID)52301;
int serial = -1000;
byte[] Frame(DATA packet, int? id = null)
{
    packet.Id = id ?? ++serial;
    if (packet.Src == ID.NONE) packet.Src = server;
    var data = packet.Bytes;
    data[2] = (byte)(magic >> 16);
    data[3] = (byte)(magic >> 24);
    data[1] = (byte)data[2..32].Sum(b => b);
    return data;
}

void Send(DATA packet, int? id = null)
{
    var data = Frame(packet, id);
    // A DATA frame may straddle transport boundaries.
    channel.Write(data.AsSpan(0, 13));
    channel.Write(data.AsSpan(13));
}

DATA Read()
{
    var data = new byte[64];
    channel.ReadExactly(data.AsSpan(0, 32));
    if (data[1] != (byte)data[2..32].Sum(b => b) ||
        data[2] != (byte)(magic >> 16) || data[3] != (byte)(magic >> 24))
        throw new InvalidDataException("Invalid checksum or magic");
    data[1] = data[2] = data[3] = 0;
    if (new DATA(data).IsBigPackage) channel.ReadExactly(data.AsSpan(32, 32));
    return new DATA(data);
}

var mac = channel.Identify(Send, Read);
if (mac.MachineName != "MAC" || mac.Src is ID.NONE or ID.ALL)
    throw new InvalidDataException("No Mac identification");
Console.WriteLine($"PASS  PowerToys {ReferenceChannel.Mode} identification");

// Echo full input frames without the fragmentation used by the compatibility tests.
if (args.Length > 1 && args[1] == "--benchmark")
{
    socket.NoDelay = true;
    var copies = new List<double>();
    int fragments = 0, interleaved = 0;
    long started = 0;
    while (true)
    {
        var packet = Read();
        if (packet.Type == PackageType.ByeBye) break;
        if (packet.Type == PackageType.ClipboardImage)
        {
            if (fragments++ == 0) started = Stopwatch.GetTimestamp();
            continue;
        }
        if (packet.Type == PackageType.ClipboardDataEnd)
        {
            if (fragments != (1048576 + 47) / 48) throw new InvalidDataException("Incomplete benchmark image");
            copies.Add(Stopwatch.GetElapsedTime(started).TotalMilliseconds);
            fragments = interleaved = 0;
            continue;
        }
        if (fragments > 0 && ++interleaved > 100)
            throw new InvalidDataException("PowerToys inline input limit exceeded");
        if (packet.Type != PackageType.Mouse) continue;
        if (packet.Src != mac.Src || packet.Des != server)
            throw new InvalidDataException("Unexpected mouse sender or destination");
        channel.Write(Frame(new DATA { Type = PackageType.Mouse, Des = mac.Src, Md = packet.Md }));
    }
    await client.WaitForExitAsync(timeout.Token);
    if (client.ExitCode != 0) throw new InvalidDataException("Benchmark failed");
    if (copies.Count != 5 || fragments != 0) throw new InvalidDataException("Missing benchmark images");
    Console.WriteLine($"1 MiB images received {copies.Count}, mean {copies.Average():F1} ms");
    return;
}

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
    using var bulk = new ReferenceChannel(transfer, false, true);
    bulk.Write(new DATA { Type = PackageType.Clipboard, Src = server, MachineName = "WINDOWS" }.Bytes);
    var identification = new byte[64];
    bulk.ReadExactly(identification);
    var request = new DATA(identification);
    if (request.Type != PackageType.Clipboard || request.Src != mac.Src || request.MachineName != mac.MachineName)
        throw new InvalidDataException("Unexpected clipboard identity");
    bulk.ExpectRequestEnd();
    var payload = Enumerable.Range(0, 1048577).Select(i => (byte)i).ToArray();
    var header = new byte[1024];
    Encoding.Unicode.GetBytes($"{payload.Length}*C:\\files\\image-中文.bin").CopyTo(header, 0);
    bulk.Write(header);
    bulk.SendFile(payload, complete);
}

// Truncated payload on legacy, missing authenticated end on current PowerToys.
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
if (Read().Type != PackageType.Clipboard)
    throw new InvalidDataException("Missing clipboard offer");
Console.WriteLine("PASS  Clipboard identity, streamed file and exact contents");

// Ask for a push before opening the reverse control socket. Hold the clipboard
// handshake until a second copy is announced, with no sleeps or timing guesses.
Send(new DATA { Type = PackageType.ClipboardAsk, Src = server, Des = mac.Src, MachineName = "WINDOWS" });
using var callback = await clipboard.AcceptSocketAsync(timeout.Token);
callback.ReceiveTimeout = 10000;

// Open a second connection as Windows would after learning the Mac's address.
using var reverse = new TcpClient();
await reverse.ConnectAsync(IPAddress.Loopback, port + 3, timeout.Token);
reverse.ReceiveTimeout = 10000;
using var inbound = new ReferenceChannel(reverse.Client, true, false);
channel = inbound;
var host = channel.Identify(Send, Read);
if (host.Src != mac.Src || host.MachineName != mac.MachineName)
    throw new InvalidDataException("Mac host identity changed");
Console.WriteLine("PASS  Windows initiated a connection to the Mac host");

void ReceiveFile(ReferenceChannel stream, PackageType expectedType, ClipboardPostAction action)
{
    stream.Write(new DATA {
        Type = PackageType.Clipboard, Src = server, MachineName = "WINDOWS", PostAction = action
    }.Bytes);
    var response = new byte[64];
    stream.ReadExactly(response);
    var sender = new DATA(response);
    if (sender.Type != expectedType || sender.Src != mac.Src || sender.MachineName != mac.MachineName)
        throw new InvalidDataException("Unexpected source of the file");
    stream.EndRequest();
    var metadata = new byte[1024];
    stream.ReadExactly(metadata);
    var fields = Encoding.Unicode.GetString(metadata).TrimEnd('\0').Split('*');
    if (fields[0] != "1048577" || !fields[1].EndsWith(@"\image-中文.bin", StringComparison.Ordinal))
        throw new InvalidDataException($"Wrong file for {expectedType}: {fields[0]} bytes, {fields[1]}");
    var received = new byte[1048577];
    stream.ReadExactly(received);
    if (received.Where((b, i) => b != (byte)i).Any()) throw new InvalidDataException("Incorrect file data");
    stream.ExpectFileEnd(received.Length);
}

using var pull = new TcpClient();
await pull.ConnectAsync(IPAddress.Loopback, port + 2, timeout.Token);
pull.ReceiveTimeout = 10000;
using var incoming = new ReferenceChannel(pull.Client, true, true);
ReceiveFile(incoming, PackageType.Clipboard, ClipboardPostAction.Desktop);
Console.WriteLine("PASS  Windows pulled a dropped file from the Mac and verified every byte");
channel = outbound;
void ExpectKey(int vk, bool released)
{
    DATA packet;
    do { packet = Read(); } while (packet.Type != PackageType.Keyboard);
    if (packet.Kd.wVk != vk || ((packet.Kd.dwFlags & 0x80) != 0) != released)
        throw new InvalidDataException($"Expected key {vk}, released={released}, got {packet.Kd.wVk}/{packet.Kd.dwFlags}");
}
DATA replacement;
do { replacement = Read(); } while (replacement.Type != PackageType.Clipboard);
ExpectKey(0xA2, true);
using var pushed = new ReferenceChannel(callback, false, true);
ReceiveFile(pushed, PackageType.ClipboardPush, ClipboardPostAction.Other);
Console.WriteLine("PASS  ClipboardPush serves the requested file across a later copy and a concurrent drop");

// Windows sends on both sockets. Delay one copy until after a burst of
// movement and a counter wrap. A key-up can get an earlier ID but reach
// the socket lock later. Legitimate key repeats each have their own ID.
DATA Key(int vk, bool up = false) => new() {
    Type = PackageType.Keyboard, Des = mac.Src, Kd = new KEYBDDATA { wVk = vk, dwFlags = up ? 0x80 : 0 }
};
serial = -64;
Send(Key(0x4B));
int firstDown = serial;
int release = ++serial;
Send(Key(0x44));
for (int i = 0; i < 128; ++i)
    Send(new DATA { Type = PackageType.Mouse, Des = mac.Src, Md = new MOUSEDATA { X = i, Y = 50, dwFlags = 0x200 } });
Send(Key(0x4B, true), release);
ExpectKey(0x4B, false);
ExpectKey(0x44, false);
ExpectKey(0x4B, true);
for (int i = 0; i < 80; ++i) Send(Key(0x44));
for (int i = 0; i < 80; ++i) ExpectKey(0x44, false);
channel = inbound;
Send(Key(0x4B), firstDown);
Send(Key(0x4B, true), release);
Send(Key(0x44, true));
channel = outbound;
ExpectKey(0x44, true);
Console.WriteLine("PASS  Delayed duplicate input, counter wrap and out-of-order key release on two sockets");
// Withhold the rest of each release until the press has been echoed. No third
// input can unblock a reader waiting for more than the remaining bytes.
for (int offset = 1; offset < Package.PACKAGE_SIZE; ++offset)
{
    byte[] pair = [.. Frame(Key(0x53)), .. Frame(Key(0x53, true))];
    channel.FragmentPair(pair, Package.PACKAGE_SIZE + offset, () => ExpectKey(0x53, false));
    ExpectKey(0x53, true);
}
Console.WriteLine("PASS  Every split of a final key release completes without further input");

// Pause halfway through an inline transfer until a live keyboard reply arrives.
byte[] image = RandomNumberGenerator.GetBytes(1024 * 1024);
using var batch = new MemoryStream();
foreach (var chunk in image.Chunk(48))
{
    byte[] raw = new byte[Package.PACKAGE_SIZE_EX];
    chunk.CopyTo(raw, 16);
    batch.Write(Frame(new DATA(raw) { Type = PackageType.ClipboardImage, Des = ID.ALL }));
}
int half = (int)batch.Length / Package.PACKAGE_SIZE_EX / 2 * Package.PACKAGE_SIZE_EX;
channel.Write(batch.GetBuffer().AsSpan(0, half));
Send(Key(0x4D));
ExpectKey(0x4D, false);
channel.Write(batch.GetBuffer().AsSpan(half, (int)batch.Length - half));
Send(new DATA { Type = PackageType.ClipboardDataEnd, Des = ID.ALL });
using var copy = new MemoryStream();
while (true)
{
    var part = Read();
    if (part.Type == PackageType.ClipboardDataEnd) break;
    if (part.Type != PackageType.ClipboardImage || part.Src != mac.Src || part.Des != ID.ALL)
        throw new InvalidDataException("Unexpected inline image message");
    copy.Write(part.Bytes, 16, 48);
}
if (copy.Length != (image.Length + 47) / 48 * 48 ||
    !copy.GetBuffer().AsSpan(0, image.Length).SequenceEqual(image) ||
    copy.GetBuffer().AsSpan(image.Length, (int)copy.Length - image.Length).ContainsAnyExcept((byte)0))
    throw new InvalidDataException("Incorrect inline image or padding");
Console.WriteLine("PASS  1 MiB inline image round trip with keyboard input during transfer");

channel = inbound;
Send(new DATA { Type = PackageType.ByeBye, Des = ID.ALL });
await client.WaitForExitAsync(timeout.Token);
if (client.ExitCode != 0) throw new InvalidDataException("Mac transfer failed");
Console.WriteLine("PASS  A single ByeBye disconnected both directions of the paired session");

// The referenced classes also use these Windows-only application services.
namespace MouseWithoutBorders.Core
{
    internal static class Logger
    {
        internal static void LogDebug(string _) {}
        internal static void Log(object _) {}
        internal static string FormatException(Exception e) => e.Message;
    }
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
