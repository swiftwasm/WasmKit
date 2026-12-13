import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// The host side of the kernel console (hvc0): the terminal in raw mode,
/// with input read on a thread of its own and handed to the kernel at its
/// next safe point (see ``KernelHost/deliverIrqs()``).
final class Console: @unchecked Sendable {
    /// Ctrl-] quits, as in unkernel's own CLI.
    static let quitByte: UInt8 = 0x1d

    private var savedTermios = termios()
    private var isRaw = false
    private let interactive = isatty(STDIN_FILENO) != 0

    /// Called with each chunk of input (on the reader thread).
    var onInput: ([UInt8]) -> Void = { _ in }
    /// Called when the terminal size changes.
    var onResize: () -> Void = {}
    /// Called on Ctrl-] or the end of input.
    var onQuit: () -> Void = {}

    private var winchSource: DispatchSourceSignal?

    func start() {
        if interactive {
            tcgetattr(STDIN_FILENO, &savedTermios)
            var raw = savedTermios
            cfmakeraw(&raw)
            // Keep output post-processing off too: the guest tty sends CRLF.
            tcsetattr(STDIN_FILENO, TCSANOW, &raw)
            isRaw = true
        }
        signal(SIGWINCH, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGWINCH)
        source.setEventHandler { [weak self] in self?.onResize() }
        source.resume()
        winchSource = source

        let thread = Thread { [self] in readLoop() }
        thread.name = "console input"
        thread.start()
    }

    private func readLoop() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 {
                // End of input: in a script, keep the kernel running until
                // it powers off; a terminal that went away quits.
                if interactive { onQuit() }
                return
            }
            let chunk = Array(buffer[0..<n])
            if interactive, chunk.contains(Self.quitByte) {
                onQuit()
                return
            }
            onInput(chunk)
        }
    }

    /// The guest tty's size, `rows << 16 | cols`, or 0 when unknown.
    var size: UInt32 {
        var ws = winsize()
        guard ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 else { return 0 }
        return UInt32(ws.ws_row) << 16 | UInt32(ws.ws_col)
    }

    func write(_ bytes: UnsafeRawBufferPointer) {
        var rest = bytes
        while !rest.isEmpty {
            let n = Foundation.write(STDOUT_FILENO, rest.baseAddress, rest.count)
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            rest = UnsafeRawBufferPointer(rebasing: rest[n...])
        }
    }

    func restore() {
        if isRaw {
            tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
            isRaw = false
        }
    }
}
