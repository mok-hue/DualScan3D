import Foundation

enum SimpleZipper {
    enum ZipError: LocalizedError {
        case emptyDirectory
        case failedToReadFile(String)

        var errorDescription: String? {
            switch self {
            case .emptyDirectory:
                return "Папка с исходными файлами пуста."
            case .failedToReadFile(let name):
                return "Не удалось прочитать файл \(name)."
            }
        }
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<data.count {
                let idx = Int((crc ^ UInt32(ptr[i])) & 0xFF)
                crc = crcTable[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    static func zipDirectory(at sourceDir: URL, to destinationZipURL: URL) throws {
        let fm = FileManager.default
        let enumerator = fm.enumerator(
            at: sourceDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        var files: [(relativePath: String, url: URL)] = []
        let basePath = sourceDir.standardizedFileURL.path

        while let itemURL = enumerator?.nextObject() as? URL {
            let values = try itemURL.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                let fullPath = itemURL.standardizedFileURL.path
                var rel = fullPath
                if rel.hasPrefix(basePath) {
                    rel.removeFirst(basePath.count)
                    if rel.hasPrefix("/") { rel.removeFirst() }
                }
                if !rel.isEmpty {
                    files.append((rel, itemURL))
                }
            }
        }

        guard !files.isEmpty else {
            throw ZipError.emptyDirectory
        }

        if fm.fileExists(atPath: destinationZipURL.path) {
            try? fm.removeItem(at: destinationZipURL)
        }

        var archive = Data()
        var centralDirectory = Data()

        for file in files {
            guard let fileData = try? Data(contentsOf: file.url) else {
                throw ZipError.failedToReadFile(file.relativePath)
            }
            let nameData = Data(file.relativePath.utf8)
            let crc = crc32(fileData)
            let fileSize = UInt32(fileData.count)
            let localHeaderOffset = UInt32(archive.count)

            // Local file header (STORE method = 0)
            archive.appendUInt32LE(0x04034B50)
            archive.appendUInt16LE(20) // version needed
            archive.appendUInt16LE(0x0800) // UTF-8 filename flag
            archive.appendUInt16LE(0) // method: STORE
            archive.appendUInt16LE(0) // mod time
            archive.appendUInt16LE(0) // mod date
            archive.appendUInt32LE(crc)
            archive.appendUInt32LE(fileSize)
            archive.appendUInt32LE(fileSize)
            archive.appendUInt16LE(UInt16(nameData.count))
            archive.appendUInt16LE(0) // extra length
            archive.append(nameData)
            archive.append(fileData)

            // Central directory header
            centralDirectory.appendUInt32LE(0x02014B50)
            centralDirectory.appendUInt16LE(20) // version made by
            centralDirectory.appendUInt16LE(20) // version needed
            centralDirectory.appendUInt16LE(0x0800) // UTF-8
            centralDirectory.appendUInt16LE(0) // STORE
            centralDirectory.appendUInt16LE(0) // mod time
            centralDirectory.appendUInt16LE(0) // mod date
            centralDirectory.appendUInt32LE(crc)
            centralDirectory.appendUInt32LE(fileSize)
            centralDirectory.appendUInt32LE(fileSize)
            centralDirectory.appendUInt16LE(UInt16(nameData.count))
            centralDirectory.appendUInt16LE(0) // extra len
            centralDirectory.appendUInt16LE(0) // comment len
            centralDirectory.appendUInt16LE(0) // disk number
            centralDirectory.appendUInt16LE(0) // internal attrs
            centralDirectory.appendUInt32LE(0) // external attrs
            centralDirectory.appendUInt32LE(localHeaderOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of central directory record
        archive.appendUInt32LE(0x06054B50)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(UInt16(files.count))
        archive.appendUInt16LE(UInt16(files.count))
        archive.appendUInt32LE(cdSize)
        archive.appendUInt32LE(cdOffset)
        archive.appendUInt16LE(0)

        try archive.write(to: destinationZipURL, options: .atomic)
    }
}

private extension Data {
    mutating func appendUInt16LE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
