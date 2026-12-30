import Foundation

/// Builds the frame channel for a host: a TCP connection to the host's
/// `kestrel-remote` daemon endpoint. TCP+token over the tailnet is the
/// one transport; the daemon token (when configured) rides in the
/// Hello handshake. There is no transport fallback to renegotiate.
enum RemoteFrameChannelFactory {
    static func makeChannel(
        host: RemoteHost,
        daemonPortOverride: Int? = nil
    ) -> RemoteFrameChannel {
        TCPRemoteFrameChannel(
            host: host.host,
            port: daemonPortOverride ?? host.effectiveDaemonPort)
    }
}
