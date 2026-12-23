import Foundation

/// 跨进程音频环形缓冲：扩展是生产者（写），主 App 是消费者（读）。
///
/// 为什么不用 UserDefaults 传音频：音频是连续流，每秒 32KB，
/// UserDefaults 不适合。共享容器里的 mmap 文件是 Broadcast 扩展
/// 转发音频给主 App 的常规做法，扩展只写内存、不做重活，
/// 不会撞上扩展约 50MB 的内存上限。
///
/// 文件布局：
///   [0..<8)    writeIndex: UInt64  累计写入的采样点总数（只增不减）
///   [8..<16)   capacity:   UInt64  环容量（采样点数）
///   [16...]    samples:    Int16   环形存放的采样
final class AudioRingBuffer {
    private static let headerSize = 16

    private let capacity: Int
    private var mapped: UnsafeMutableRawPointer?
    private var mappedLength: Int = 0
    private var fileHandle: FileHandle?

    /// 消费者（主 App）已读到的位置。
    private var readIndex: UInt64 = 0

    private var samplesPointer: UnsafeMutablePointer<Int16>? {
        guard let mapped else { return nil }
        return mapped.advanced(by: Self.headerSize)
            .assumingMemoryBound(to: Int16.self)
    }

    private var writeIndexPointer: UnsafeMutablePointer<UInt64>? {
        mapped?.assumingMemoryBound(to: UInt64.self)
    }

    init?(capacity: Int = SharedConfig.ringCapacitySamples) {
        self.capacity = capacity
        guard let url = SharedConfig.audioRingURL else { return nil }

        let totalLength = Self.headerSize + capacity * MemoryLayout<Int16>.size
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forUpdating: url) else { return nil }
        fileHandle = handle

        // 文件不够大就撑到目标大小（新文件是 0 字节）。
        let currentSize = (try? handle.seekToEnd()) ?? 0
        if currentSize < UInt64(totalLength) {
            try? handle.truncate(atOffset: UInt64(totalLength))
        }
        try? handle.seek(toOffset: 0)

        let fd = handle.fileDescriptor
        let ptr = mmap(nil, totalLength, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        guard ptr != MAP_FAILED, let ptr else { return nil }
        mapped = ptr
        mappedLength = totalLength

        // 写入容量标记（两个进程写同一个值，无害）。
        ptr.advanced(by: 8).assumingMemoryBound(to: UInt64.self).pointee = UInt64(capacity)
    }

    deinit {
        if let mapped {
            munmap(mapped, mappedLength)
        }
        try? fileHandle?.close()
    }

    // MARK: - 生产者（扩展调用）

    /// 追加 Int16 采样。写满环就覆盖最旧的，永不阻塞。
    func write(_ samples: UnsafeBufferPointer<Int16>) {
        guard let dst = samplesPointer, let writePtr = writeIndexPointer,
              !samples.isEmpty, let src = samples.baseAddress else { return }
        var index = writePtr.pointee
        var offset = 0
        while offset < samples.count {
            let pos = Int(index % UInt64(capacity))
            let chunk = min(capacity - pos, samples.count - offset)
            dst.advanced(by: pos).update(from: src.advanced(by: offset), count: chunk)
            index += UInt64(chunk)
            offset += chunk
        }
        // 最后再发布 writeIndex，消费者看到新 index 时数据已写好。
        writePtr.pointee = index
    }

    func write(_ samples: [Int16]) {
        samples.withUnsafeBufferPointer { write($0) }
    }

    // MARK: - 消费者（主 App 调用）

    /// 把读位置对齐到最新写入处，丢弃积压的旧音频（刚启动时用）。
    func skipToLatest() {
        readIndex = writeIndexPointer?.pointee ?? 0
    }

    /// 读出自上次以来新写入的采样。没有新数据返回空数组。
    /// 若生产者写得太快、旧数据已被覆盖，直接跳到能读的最旧位置。
    func readAvailable(maxSamples: Int = 16_000) -> [Int16] {
        guard let src = samplesPointer, let writePtr = writeIndexPointer else { return [] }
        let latest = writePtr.pointee
        if latest <= readIndex { return [] }

        // 落后超过一整圈：被覆盖的部分丢掉。
        if latest - readIndex > UInt64(capacity) {
            readIndex = latest - UInt64(capacity)
        }
        let count = min(Int(latest - readIndex), maxSamples)
        var result = [Int16](repeating: 0, count: count)
        var offset = 0
        var index = readIndex
        while offset < count {
            let pos = Int(index % UInt64(capacity))
            let chunk = min(capacity - pos, count - offset)
            result.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                base.advanced(by: offset).update(from: src.advanced(by: pos), count: chunk)
            }
            index += UInt64(chunk)
            offset += chunk
        }
        readIndex += UInt64(count)
        return result
    }
}
