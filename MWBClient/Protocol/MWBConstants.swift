import Foundation

enum MWBConstants {
    // Port layout (matching Windows MWB, TcpPort default = 15100):
    //   TcpPort     (15100) = Clipboard server  (AcceptConnectionAndSendClipboardData)
    //   TcpPort + 1 (15101) = Message/input server (TCPServerThread → MainTCPRoutine)
    //   Client connects to TcpPort + 1 for input, TcpPort for clipboard
    static let clipboardPort: UInt16 = 15100

    static let smallPacketSize = 32
    static let bigPacketSize = 64
    static let dataFieldSize = 48
}
