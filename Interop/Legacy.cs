using System.Net.Sockets;
using System.Security.Cryptography;
using MouseWithoutBorders.Core;

// Use the tagged Encryption.cs for both cipher directions. The Windows app
// surrounds these streams with a random block and a repeated DATA challenge.
internal sealed class ReferenceChannel : IDisposable
{
    internal const string Mode = "legacy";
    private readonly NetworkStream network;
    private readonly MemoryStream output = new();
    private readonly Stream writer;
    private readonly Stream reader;

    internal ReferenceChannel(Socket socket, bool client, bool clipboard)
    {
        Encryption.InitEncryption();
        network = new NetworkStream(socket);
        writer = Encryption.GetEncryptedStream(output);
        Write(RandomNumberGenerator.GetBytes(Encryption.SymAlBlockSize));
        reader = Encryption.GetDecryptedStream(network);
        reader.ReadExactly(new byte[Encryption.SymAlBlockSize]);
    }

    internal DATA Identify(Action<DATA, int?> send, Func<DATA> read)
    {
        var hello = new DATA(RandomNumberGenerator.GetBytes(Package.PACKAGE_SIZE_EX)) {
            Type = PackageType.Handshake, MachineName = "WINDOWS"
        };
        for (int i = 0; i < 10; ++i) send(hello, hello.Id);
        for (int i = 0; i < 10; ++i)
        {
            var packet = read();
            if (packet.Type != PackageType.Handshake) throw new InvalidDataException("Missing challenge");
            packet.Type = PackageType.HandshakeAck;
            packet.Src = ID.NONE;
            packet.MachineName = "WINDOWS";
            packet.Machine1 = ~packet.Machine1;
            packet.Machine2 = ~packet.Machine2;
            packet.Machine3 = ~packet.Machine3;
            packet.Machine4 = ~packet.Machine4;
            send(packet, packet.Id);
        }
        DATA reply = null;
        for (int i = 0; i < 10; ++i)
        {
            reply = read();
            if (reply.Type != PackageType.HandshakeAck ||
                reply.Machine1 != ~hello.Machine1 || reply.Machine2 != ~hello.Machine2 ||
                reply.Machine3 != ~hello.Machine3 || reply.Machine4 != ~hello.Machine4)
                throw new InvalidDataException("Invalid challenge response");
        }
        return reply;
    }

    internal void Write(ReadOnlySpan<byte> bytes)
    {
        writer.Write(bytes);
        if (output.Length > 0)
        {
            network.Write(output.GetBuffer(), 0, (int)output.Length);
            output.SetLength(0);
        }
    }

    // Split after encryption so the second frame can start with a partial block.
    internal void FragmentPair(byte[] pair, int split, Action firstReceived)
    {
        writer.Write(pair);
        network.Write(output.GetBuffer(), 0, split);
        firstReceived();
        network.Write(output.GetBuffer(), split, (int)output.Length - split);
        output.SetLength(0);
    }

    internal void ReadExactly(Span<byte> bytes) => reader.ReadExactly(bytes);
    internal void EndRequest() {}
    internal void ExpectRequestEnd() {}

    internal void SendFile(byte[] payload, bool complete)
    {
        if (!complete)
        {
            Write(payload.AsSpan(0, payload.Length - 17));
            return;
        }
        Write(payload);
        Write(new byte[Package.PACKAGE_SIZE - payload.Length % Package.PACKAGE_SIZE]);
    }

    internal void ExpectFileEnd(int length)
    {
        var padding = new byte[Package.PACKAGE_SIZE - length % Package.PACKAGE_SIZE];
        reader.ReadExactly(padding);
        if (padding.Any(b => b != 0) || reader.ReadByte() != -1) throw new InvalidDataException("Bad file padding");
    }

    public void Dispose()
    {
        writer.Dispose();
        reader.Dispose();
        output.Dispose();
        network.Dispose();
    }
}
