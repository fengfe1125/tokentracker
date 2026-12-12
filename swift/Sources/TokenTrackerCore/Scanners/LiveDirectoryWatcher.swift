//
//  LiveDirectoryWatcher.swift
//  TokenTrackerCore
//
//  轻量 FSEvents 目录监听：监控各 Agent 活跃日志根目录的文件写入事件，
//  防抖后唤醒实时会话探测与增量扫描，避免仅依赖主窗口可见的定时轮询。
//

import Foundation
#if canImport(CoreServices)
import CoreServices
#endif

public final class LiveDirectoryWatcher: @unchecked Sendable {
    private final class CallbackBox: @unchecked Sendable {
        weak var owner: LiveDirectoryWatcher?
        init(_ owner: LiveDirectoryWatcher) { self.owner = owner }
    }

    private let directories: [String]
    private let latency: TimeInterval
    private let debounceInterval: TimeInterval
    private let onChange: @Sendable ([String]) -> Void

    private let queue = DispatchQueue(label: "tokentracker.live.fsevents", qos: .utility)
    private let lock = NSLock()
    #if canImport(CoreServices)
    private var stream: FSEventStreamRef?
    #endif
    private var pendingPaths: Set<String> = []
    private var debounceWorkItem: DispatchWorkItem?
    private var started = false

    public init(directories: [String],
                latency: TimeInterval = 0.5,
                debounceInterval: TimeInterval = 0.5,
                onChange: @escaping @Sendable ([String]) -> Void) {
        self.directories = Self.existingDirectories(from: directories)
        self.latency = max(0.1, latency)
        self.debounceInterval = max(0.05, debounceInterval)
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    /// 过滤并标准化当前存在的目录路径（去重、解析符号链接）。
    public static func existingDirectories(from raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        let fm = FileManager.default
        for item in raw {
            let expanded = expandPath(item)
            var isDir: ObjCBool = false
            guard !expanded.isEmpty,
                  fm.fileExists(atPath: expanded, isDirectory: &isDir),
                  isDir.boolValue else { continue }
            let resolved = realPath(expanded)
            if seen.insert(resolved).inserted {
                out.append(resolved)
            }
        }
        return out
    }

    public var watchedDirectories: [String] { directories }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    public func start() {
        #if canImport(CoreServices)
        lock.lock()
        defer { lock.unlock() }
        guard !started, !directories.isEmpty else { return }

        let box = CallbackBox(self)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(box).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<CallbackBox>.fromOpaque(ptr).retain()
                return ptr
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info, numEvents > 0 else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
            guard let owner = box.owner else { return }
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            owner.handleEvents(paths: paths)
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagFileEvents
        )
        guard let streamRef = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            directories as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else {
            // context.release isn't invoked by FSEventStreamCreate on nil return.
            Unmanaged<CallbackBox>.fromOpaque(context.info!).release()
            return
        }
        // FSEventStreamCreate retains context via context.retain; balance our initial passRetained.
        Unmanaged<CallbackBox>.fromOpaque(context.info!).release()

        FSEventStreamSetDispatchQueue(streamRef, queue)
        guard FSEventStreamStart(streamRef) else {
            FSEventStreamInvalidate(streamRef)
            FSEventStreamRelease(streamRef)
            return
        }
        stream = streamRef
        started = true
        #endif
    }

    public func stop() {
        #if canImport(CoreServices)
        let streamToRelease: FSEventStreamRef?
        let workToCancel: DispatchWorkItem?
        lock.lock()
        streamToRelease = stream
        stream = nil
        workToCancel = debounceWorkItem
        debounceWorkItem = nil
        pendingPaths.removeAll()
        started = false
        lock.unlock()

        workToCancel?.cancel()
        if let streamRef = streamToRelease {
            FSEventStreamStop(streamRef)
            FSEventStreamInvalidate(streamRef)
            FSEventStreamRelease(streamRef)
        }
        #endif
    }

    private func handleEvents(paths: [String]) {
        guard !paths.isEmpty else { return }
        lock.lock()
        guard started else {
            lock.unlock()
            return
        }
        for path in paths {
            pendingPaths.insert(path)
        }
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.flushPending()
        }
        debounceWorkItem = work
        let delay = debounceInterval
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func flushPending() {
        lock.lock()
        guard started else {
            pendingPaths.removeAll()
            debounceWorkItem = nil
            lock.unlock()
            return
        }
        let batch = Array(pendingPaths).sorted()
        pendingPaths.removeAll()
        debounceWorkItem = nil
        lock.unlock()
        guard !batch.isEmpty else { return }
        onChange(batch)
    }
}
