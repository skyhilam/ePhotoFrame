import Foundation
import Observation

/// 輪播排程取消權杖。
public protocol SlideshowTimerToken: AnyObject, Sendable {
    func cancel()
}

/// 可注入的輪播時鐘介面，方便測試以模擬時鐘驗證 5 秒間隔。
@MainActor
public protocol SlideshowClock: AnyObject {
    func scheduleRepeating(
        interval: TimeInterval,
        handler: @escaping @MainActor () -> Void
    ) -> any SlideshowTimerToken
}

private final class TaskTimerToken: SlideshowTimerToken, @unchecked Sendable {
    private let task: Task<Void, Never>

    init(task: Task<Void, Never>) {
        self.task = task
    }

    func cancel() {
        task.cancel()
    }
}

/// 系統預設輪播時鐘（基於 Swift Concurrency ContinuousClock）。
@MainActor
public final class SystemSlideshowClock: SlideshowClock {
    public init() {}

    public func scheduleRepeating(
        interval: TimeInterval,
        handler: @escaping @MainActor () -> Void
    ) -> any SlideshowTimerToken {
        let safeInterval = max(0.1, interval)
        let task = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(safeInterval))
                guard !Task.isCancelled else { break }
                handler()
            }
        }
        return TaskTimerToken(task: task)
    }
}

/// 管理相框全螢幕輪播（預設每 5 秒切換、循環上一張／下一張、暫停／繼續、index clamp）。
@MainActor
@Observable
public final class SlideshowController {
    public static let defaultInterval: TimeInterval = 5.0

    public private(set) var currentIndex: Int = 0
    public private(set) var photoCount: Int = 0
    public private(set) var isPaused: Bool = false
    public let interval: TimeInterval

    private final class TimerTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: (any SlideshowTimerToken)?

        var hasToken: Bool {
            lock.withLock { token != nil }
        }

        func replace(with newToken: (any SlideshowTimerToken)?) {
            let old = lock.withLock { () -> (any SlideshowTimerToken)? in
                let prev = token
                token = newToken
                return prev
            }
            old?.cancel()
        }

        func cancelAndClear() {
            replace(with: nil)
        }
    }

    private let clock: any SlideshowClock
    private let tokenBox = TimerTokenBox()

    public init(
        interval: TimeInterval = SlideshowController.defaultInterval,
        clock: (any SlideshowClock)? = nil
    ) {
        self.interval = max(0.1, interval)
        self.clock = clock ?? SystemSlideshowClock()
    }

    deinit {
        tokenBox.cancelAndClear()
    }

    public func updatePhotoCount(_ count: Int) {
        let sanitizedCount = max(0, count)
        let previousCount = photoCount
        photoCount = sanitizedCount

        if sanitizedCount == 0 {
            currentIndex = 0
            stopTimer()
            return
        }

        currentIndex = min(max(0, currentIndex), sanitizedCount - 1)

        if sanitizedCount <= 1 {
            stopTimer()
        } else if !isPaused && (!tokenBox.hasToken || previousCount <= 1) {
            restartTimer()
        }
    }

    public func next() {
        guard photoCount > 0 else { return }
        currentIndex = (currentIndex + 1) % photoCount
        if !isPaused && photoCount > 1 {
            restartTimer()
        }
    }

    public func previous() {
        guard photoCount > 0 else { return }
        currentIndex = (currentIndex - 1 + photoCount) % photoCount
        if !isPaused && photoCount > 1 {
            restartTimer()
        }
    }

    public func select(index: Int) {
        guard photoCount > 0 else {
            currentIndex = 0
            return
        }
        currentIndex = min(max(0, index), photoCount - 1)
        if !isPaused && photoCount > 1 {
            restartTimer()
        }
    }

    public func pause() {
        guard !isPaused else { return }
        isPaused = true
        stopTimer()
    }

    public func resume() {
        guard isPaused else { return }
        isPaused = false
        if photoCount > 1 {
            restartTimer()
        }
    }

    public func togglePause() {
        if isPaused {
            resume()
        } else {
            pause()
        }
    }

    public func stop() {
        stopTimer()
    }

    private func advanceFromTimer() {
        guard !isPaused, photoCount > 1 else { return }
        currentIndex = (currentIndex + 1) % photoCount
    }

    private func restartTimer() {
        stopTimer()
        guard !isPaused, photoCount > 1 else { return }
        let newToken = clock.scheduleRepeating(interval: interval) { [weak self] in
            self?.advanceFromTimer()
        }
        tokenBox.replace(with: newToken)
    }

    private func stopTimer() {
        tokenBox.cancelAndClear()
    }
}
