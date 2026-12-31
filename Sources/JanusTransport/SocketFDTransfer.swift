import Darwin
import Foundation
import JanusProtocol

/// Safe `SCM_RIGHTS` file-descriptor transfer over an `AF_UNIX` stream socket.
public enum SocketFDTransfer {
    private static func darwinAlign32(_ size: Int) -> Int {
        let mask = MemoryLayout<UInt32>.size - 1
        return (size + mask) & ~mask
    }

    private static var cmsgHeaderAlignedSize: Int {
        darwinAlign32(MemoryLayout<cmsghdr>.size)
    }

    private static func cmsgSpace(_ dataLength: Int) -> Int {
        cmsgHeaderAlignedSize + darwinAlign32(dataLength)
    }

    private static func cmsgLen(_ dataLength: Int) -> socklen_t {
        socklen_t(cmsgHeaderAlignedSize + dataLength)
    }

    /// Sends one file descriptor alongside a 1-byte tag over `socketFD`.
    public static func sendFD(_ fd: Int32, over socketFD: Int32, tag: UInt8 = 1) throws {
        guard fd >= 0 else {
            throw JanusError(code: .internalError, detailCode: "invalid_fd_to_send")
        }
        var tagByte = tag
        let controlSpace = cmsgSpace(MemoryLayout<Int32>.size)
        let controlBuf = UnsafeMutableRawPointer.allocate(
            byteCount: controlSpace,
            alignment: MemoryLayout<cmsghdr>.alignment
        )
        defer { controlBuf.deallocate() }
        controlBuf.initializeMemory(as: UInt8.self, repeating: 0, count: controlSpace)

        let cmsgPtr = controlBuf.bindMemory(to: cmsghdr.self, capacity: 1)
        cmsgPtr.pointee.cmsg_len = cmsgLen(MemoryLayout<Int32>.size)
        cmsgPtr.pointee.cmsg_level = SOL_SOCKET
        cmsgPtr.pointee.cmsg_type = SCM_RIGHTS
        controlBuf.advanced(by: cmsgHeaderAlignedSize).storeBytes(of: fd, as: Int32.self)

        let sent = withUnsafeMutablePointer(to: &tagByte) { bytePtr -> Int in
            var iov = iovec(iov_base: bytePtr, iov_len: 1)
            return withUnsafeMutablePointer(to: &iov) { iovPtr in
                var msg = msghdr()
                msg.msg_iov = iovPtr
                msg.msg_iovlen = 1
                msg.msg_control = controlBuf
                msg.msg_controllen = socklen_t(controlSpace)
                return sendmsg(socketFD, &msg, 0)
            }
        }
        guard sent == 1 else {
            throw JanusError(code: .hostUnavailable, detailCode: "sendmsg_fd_failed")
        }
    }

    /// Receives one file descriptor and its 1-byte tag from `socketFD`.
    /// Closes any unexpected extra descriptors returned by the kernel.
    public static func receiveFD(over socketFD: Int32) throws -> (fd: Int32, tag: UInt8) {
        var tagByte: UInt8 = 0
        let controlSpace = cmsgSpace(MemoryLayout<Int32>.size)
        let controlBuf = UnsafeMutableRawPointer.allocate(
            byteCount: controlSpace,
            alignment: MemoryLayout<cmsghdr>.alignment
        )
        defer { controlBuf.deallocate() }
        controlBuf.initializeMemory(as: UInt8.self, repeating: 0, count: controlSpace)

        var msg = msghdr()
        let received = withUnsafeMutablePointer(to: &tagByte) { bytePtr -> Int in
            var iov = iovec(iov_base: bytePtr, iov_len: 1)
            return withUnsafeMutablePointer(to: &iov) { iovPtr in
                msg.msg_iov = iovPtr
                msg.msg_iovlen = 1
                msg.msg_control = controlBuf
                msg.msg_controllen = socklen_t(controlSpace)
                return recvmsg(socketFD, &msg, 0)
            }
        }
        guard received == 1 else {
            throw JanusError(code: .hostUnavailable, detailCode: "recvmsg_fd_failed")
        }

        let controlBytes = Int(msg.msg_controllen)
        guard controlBytes >= cmsgHeaderAlignedSize else {
            throw JanusError(code: .hostUnavailable, detailCode: "missing_scm_rights")
        }

        var receivedFD: Int32 = -1
        var offset = 0
        while offset + MemoryLayout<cmsghdr>.size <= controlBytes {
            let hdrPtr = controlBuf.advanced(by: offset).bindMemory(to: cmsghdr.self, capacity: 1)
            let hdr = hdrPtr.pointee
            let len = Int(hdr.cmsg_len)
            guard len >= MemoryLayout<cmsghdr>.size, offset + len <= controlBytes else { break }

            if hdr.cmsg_level == SOL_SOCKET && hdr.cmsg_type == SCM_RIGHTS {
                let dataOffset = offset + cmsgHeaderAlignedSize
                let dataLen = len - cmsgHeaderAlignedSize
                let count = dataLen / MemoryLayout<Int32>.size
                for idx in 0..<count {
                    let fd = controlBuf.advanced(by: dataOffset + idx * MemoryLayout<Int32>.size)
                        .load(as: Int32.self)
                    if receivedFD < 0 {
                        receivedFD = fd
                    } else if fd >= 0 {
                        close(fd)
                    }
                }
            }
            offset += darwinAlign32(len)
        }

        guard receivedFD >= 0 else {
            throw JanusError(code: .hostUnavailable, detailCode: "no_fd_received")
        }
        return (receivedFD, tagByte)
    }

    /// Reads all bytes from a received descriptor up to `maxBytes`, rewinding to offset 0 first,
    /// and always closes the descriptor before returning.
    public static func readAllAndClose(fd: Int32, maxBytes: Int = 64 * 1024 * 1024) throws -> Data {
        defer { close(fd) }
        _ = lseek(fd, 0, SEEK_SET)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw JanusError(code: .internalError, detailCode: "fd_read_failed")
            }
            if data.count + n > maxBytes {
                throw JanusError(code: .invalidRequest, detailCode: "fd_payload_too_large")
            }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    /// Creates an immediately-unlinked `0600` temp file descriptor inside a `0700` directory
    /// for anonymous `SCM_RIGHTS` binary handoff (kernel frees storage on final close).
    public static func createAnonymousFD(with data: Data, directory: String? = nil) throws -> Int32 {
        let dirPath = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("janus-fd-\(getuid())")
            .path
        let fm = FileManager.default
        var st = stat()
        if lstat(dirPath, &st) != 0 {
            try fm.createDirectory(
                atPath: dirPath,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(dirPath, 0o700)
            guard lstat(dirPath, &st) == 0 else {
                throw JanusError(code: .internalError, detailCode: "fd_dir_stat_failed")
            }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(), (st.st_mode & 0o077) == 0 else {
            throw JanusError(code: .internalError, detailCode: "fd_dir_insecure")
        }

        let template = (dirPath as NSString).appendingPathComponent("payload-\(UUID().uuidString)")
        let fd = open(template, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw JanusError(code: .internalError, detailCode: "fd_create_failed")
        }
        // Immediately unlink so no filename remains on disk even if process crashes.
        _ = unlink(template)

        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = write(fd, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw JanusError(code: .internalError, detailCode: "fd_write_failed")
                    }
                    written += n
                }
            }
            _ = lseek(fd, 0, SEEK_SET)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
}
