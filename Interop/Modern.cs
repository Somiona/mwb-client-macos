using System.Net.Sockets;
using MouseWithoutBorders.Core;

internal sealed class ReferenceChannel : IDisposable
{
    internal const string Mode = "authenticated";
    private readonly AuthenticatedStream stream;

    internal ReferenceChannel(Socket socket, bool client, bool clipboard)
    {
        stream = AuthenticatedStream.Open(socket, client, clipboard);
    }

    internal DATA Identify(Action<DATA, int?> send, Func<DATA> read)
    {
        send(new DATA { Type = PackageType.Handshake, MachineName = "WINDOWS" }, null);
        var hello = read();
        if (hello.Type != PackageType.Handshake) throw new InvalidDataException("Expected identification");
        return hello;
    }

    internal void Write(ReadOnlySpan<byte> bytes) => stream.Write(bytes);

    internal void FragmentPair(byte[] pair, int split, Action firstReceived)
    {
        stream.Write(pair.AsSpan(0, split));
        firstReceived();
        stream.Write(pair.AsSpan(split));
    }

    internal void ReadExactly(Span<byte> bytes) => stream.ReadExactly(bytes);
    internal void EndRequest() => stream.CompleteWriting();
    internal void ExpectRequestEnd()
    {
        if (stream.ReadByte() != -1) throw new InvalidDataException("Missing request end marker");
    }

    internal void SendFile(byte[] payload, bool complete)
    {
        stream.Write(payload);
        if (complete) stream.CompleteWriting();
    }

    internal void ExpectFileEnd(int length)
    {
        if (stream.ReadByte() != -1) throw new InvalidDataException("Missing payload end marker");
    }

    public void Dispose() => stream.Dispose();
}
