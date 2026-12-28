import Foundation

enum MWBConstants {
    // Port layout (matching Windows MWB, TcpPort default = 15100):
    //   TcpPort     (15100) = Clipboard server  (AcceptConnectionAndSendClipboardData)
    //   TcpPort + 1 (15101) = Message/input server (TCPServerThread → MainTCPRoutine)
    //   Client connects to TcpPort + 1 for input, TcpPort for clipboard
    static let clipboardPort: UInt16 = 15100

    static let smallPacketSize = 32
    static let bigPacketSize = 64
    static let dataFieldOffset = 16
    static let dataFieldSize = bigPacketSize - dataFieldOffset
    static let batchSize = 16 * 1024
    static let fileBlockSize = 256 * 1024
    static let clipboardBatchSize = batchSize / bigPacketSize * dataFieldSize

    static func clipboardFrameCount(_ length: Int) -> Int {
        (length + dataFieldSize - 1) / dataFieldSize
    }
}
