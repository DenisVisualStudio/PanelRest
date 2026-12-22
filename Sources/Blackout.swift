import AppKit
import IOKit.pwr_mgt
import os

/// 待机的开始 / 结束 / 异常记进系统日志，事后能查显示器到底休息了多久：
/// /usr/bin/log show --last 1d --predicate 'subsystem == "com.denis.panelrest"'
let standbyLog = Logger(subsystem: "com.denis.panelrest", category: "standby")

// MARK: - 背光亮度（私有 DisplayServices）
enum Backlight {
    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getFn: GetFn? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetFn.self) }
    private static let setFn: SetFn? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: SetFn.self) }
    static var available: Bool { getFn != nil && setFn != nil }
    static func get(_ id: CGDirectDisplayID) -> Float? {
        var v: Float = 0
        guard let f = getFn, f(id, &v) == 0 else { return nil }
        return v
    }
    static func set(_ id: CGDirectDisplayID, _ v: Float) { _ = setFn?(id, v) }
}

// MARK: - 黑屏期间保持唤醒（不让系统睡眠或显示器休眠，否则后台 AI 会停）
final class KeepAwake {
    static let shared = KeepAwake()
    private var assertion: IOPMAssertionID = 0
    func begin() {
        guard assertion == 0 else { return }
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "PanelRest: display blacked out, background tasks keep running" as CFString, &assertion)
    }
    func end() {
        guard assertion != 0 else { return }
        IOPMAssertionRelease(assertion); assertion = 0
    }
}

// MARK: - 黑屏期间降到最低刷新率（显示器内部电路少干活 → 少发热、风扇少转）
/// 同分辨率下挑刷新率最低的模式（Studio Display XDR：120 → 48 Hz）。切换要 1–2 秒且会阻塞调用线程，放后台串行队列。
/// 用 forAppOnly：进程退出（含崩溃）时系统自动恢复原模式。关闭：defaults write com.denis.panelrest lowRefresh -bool false
final class RefreshSaver {
    static let shared = RefreshSaver()
    private let q = DispatchQueue(label: "com.denis.panelrest.refresh")
    private let lock = NSLock()
    private var _wantLow = false
    private var wantLow: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _wantLow }
        set { lock.lock(); _wantLow = newValue; lock.unlock() }
    }
    private var saved: [CGDirectDisplayID: CGDisplayMode] = [:]   // 只在 q 上读写

    static var enabled: Bool { UserDefaults.standard.object(forKey: "lowRefresh") as? Bool ?? true }
    /// 全黑多少秒后才降刷新率（默认 1 分钟，2026-11-30 用户定）。defaults write com.denis.panelrest lowRefreshDelay -float 0 → 立刻降
    static var delay: Double { UserDefaults.standard.object(forKey: "lowRefreshDelay") as? Double ?? 60 }

    static func lowestMode(for id: CGDirectDisplayID, current cur: CGDisplayMode) -> CGDisplayMode? {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let all = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
        let low = all.filter {
            $0.width == cur.width && $0.height == cur.height && $0.pixelWidth == cur.pixelWidth && $0.pixelHeight == cur.pixelHeight
                && $0.refreshRate > 1 && $0.isUsableForDesktopGUI()
        }.min { $0.refreshRate < $1.refreshRate }
        guard let low, low.refreshRate < cur.refreshRate - 1 else { return nil }
        return low
    }

    private func apply(_ mode: CGDisplayMode, to id: CGDirectDisplayID) -> Bool {
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(c, id, mode, nil)
        return CGCompleteDisplayConfiguration(c, .forAppOnly) == .success
    }

    /// 画面已全黑后调用；done 在主线程回调（切换可能重置 gamma，回调里重新施加全黑）
    func lower(_ ids: [CGDirectDisplayID], done: @escaping () -> Void) {
        guard RefreshSaver.enabled else { return }
        wantLow = true
        q.async { [self] in
            guard wantLow else { return }
            for id in ids {
                // 已经是最低档就什么都不做；中途被别的程序 / 系统改回去了会再降一次（黑屏期间每 10 秒检查）
                guard let cur = CGDisplayCopyDisplayMode(id), let low = RefreshSaver.lowestMode(for: id, current: cur) else { continue }
                let t = Date()
                if apply(low, to: id), saved[id] == nil { saved[id] = cur }
                if debugInput { print(String(format: "refresh ↓ %.2f → %.2f Hz, %.2fs", cur.refreshRate, low.refreshRate, Date().timeIntervalSince(t))) }
            }
            DispatchQueue.main.async(execute: done)
        }
    }

    func restore() {
        wantLow = false
        q.async { [self] in
            guard !wantLow else { return }     // 恢复排到时又要黑屏了：保持低刷新率
            for (id, mode) in saved {
                let t = Date()
                _ = apply(mode, to: id)
                if debugInput { print(String(format: "refresh ↑ %.2f Hz, %.2fs", mode.refreshRate, Date().timeIntervalSince(t))) }
            }
            saved.removeAll()
        }
    }
}

// MARK: - 全黑一段时间后把显示器断开（2026-12-06 用户要求「相当于显示器直接断掉、待机」）
/// 先建一块同尺寸的虚拟显示器接替画面，再把真实显示器从系统里断开 → 显示器收不到信号进入待机（背光、主控、风扇都休息），
/// 后台 AI 在虚拟显示器上照常截图、点击（实测截图 5120×2880 完整桌面，窗口位置前后不变）。
/// 注意（2026-12-06 实测）：forAppOnly 管不住「断开」——PanelRest 被强杀后显示器不会自己回来，系统只剩一块 1920×1080 的占位屏，
/// 屏幕一直黑着。所以三道保险：正常退出时同步接回；断开期间另起看守进程（同一个程序带 --detach-guard），主程序一消失它就永久启用显示器；
/// 下次启动时发现 detachedDisplays 还在，也先接回。
/// 关闭：defaults write com.denis.panelrest detachPanel -bool false（退回降刷新率）
final class PanelDetach {
    static let shared = PanelDetach()
    static var enabled: Bool { UserDefaults.standard.object(forKey: "detachPanel") as? Bool ?? true }
    /// 全黑多少秒后断开（默认 60 秒）：这之前唤醒是瞬间的，之后唤醒要等显示器重新接上
    static var delay: Double { UserDefaults.standard.object(forKey: "detachDelay") as? Double ?? 60 }

    /// 断开失败后隔多久再试；显示器中途自己亮起来、收拾好以后隔多久重新断开（秒）
    static var retryDelay: Double { UserDefaults.standard.object(forKey: "detachRetryDelay") as? Double ?? 300 }
    static let settleDelay = 5.0

    /// 断开 / 接回会阻塞线程（显示器重新配置），放后台串行队列
    private let q = DispatchQueue(label: "com.denis.panelrest.detach")
    private let lock = NSLock()
    private var _detached: [CGDirectDisplayID] = []
    private var virtuals: [PRVirtualScreen] = []          // 只在 q 上读写
    private var _wantDetached = false
    private var wantDetached: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _wantDetached }
        set { lock.lock(); _wantDetached = newValue; lock.unlock() }
    }
    var isDetached: Bool { lock.lock(); defer { lock.unlock() }; return !_detached.isEmpty }
    private var guardProcess: Process?                 // 只在 q 上读写
    private static let detachedKey = "detachedDisplays"

    /// 永久启用这些显示器（看守进程 / 启动补救用；「启用」本来就是系统默认状态，写成永久无副作用）
    static func enablePermanently(_ ids: [CGDirectDisplayID]) {
        var c: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&c)
        for id in ids { _ = PRConfigureDisplayEnabled(c!, id, true) }
        CGCompleteDisplayConfiguration(c, .permanently)
    }

    /// 启动时：上次在显示器断开状态下退出（崩溃、被强杀、断电以外的情况）→ 先接回
    static func recoverIfNeeded() {
        let d = UserDefaults.standard
        guard let ids = d.array(forKey: detachedKey) as? [Int], !ids.isEmpty else { return }
        enablePermanently(ids.map { CGDirectDisplayID($0) })
        d.removeObject(forKey: detachedKey)
    }

    /// 看守进程主循环：参数为「主程序进程号 显示器号…」。主程序不在了就接回显示器并退出
    static func runGuard(_ args: [String]) -> Never {
        let parent = pid_t(args.first ?? "") ?? 0
        let ids = args.dropFirst().compactMap { CGDirectDisplayID($0) }
        while parent > 0, kill(parent, 0) == 0, getppid() == parent { usleep(150_000) }
        if debugInput { print("guard: parent \(parent) gone (ppid now \(getppid()))") }
        // 主程序刚消失时系统还在清理它的虚拟显示器，这时启用会被覆盖（实测）：启用后确认上线，没上线就重试，最多 15 秒
        let deadline = Date().addingTimeInterval(15)
        repeat {
            enablePermanently(ids)
            usleep(600_000)
            if debugInput { print("guard: enable \(ids) → online=\(online()) active=\(ids.map { CGDisplayIsActive($0) })") }
            if ids.allSatisfy({ online().contains($0) && CGDisplayIsActive($0) != 0 }) { break }
        } while Date() < deadline
        UserDefaults.standard.removeObject(forKey: detachedKey)
        exit(0)
    }

    private func startGuard(_ ids: [CGDirectDisplayID]) {
        UserDefaults.standard.set(ids.map { Int($0) }, forKey: Self.detachedKey)
        guard let exe = Bundle.main.executableURL else { return }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--detach-guard", String(getpid())] + ids.map { String($0) }
        try? p.run()
        guardProcess = p
    }
    private func stopGuard() {
        guardProcess?.terminate(); guardProcess = nil
        UserDefaults.standard.removeObject(forKey: Self.detachedKey)
    }

    private static func online() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }

    /// done(true) 在主线程回调：已断开
    func detach(_ ids: [CGDirectDisplayID], done: @escaping (Bool) -> Void) {
        wantDetached = true
        q.async { [self] in
            guard wantDetached, !isDetached else { DispatchQueue.main.async { done(self.isDetached) }; return }
            let t = Date()
            var plan: [(id: CGDirectDisplayID, origin: CGPoint, v: PRVirtualScreen)] = []
            for id in ids where CGDisplayIsActive(id) != 0 {
                guard let mode = CGDisplayCopyDisplayMode(id),
                      let v = PRVirtualScreen(pointsWide: UInt32(mode.width), high: UInt32(mode.height),
                                              pixelsWide: UInt32(mode.pixelWidth), high: UInt32(mode.pixelHeight),
                                              physicalSize: CGDisplayScreenSize(id), queue: q) else { continue }
                plan.append((id, CGDisplayBounds(id).origin, v))
            }
            // 等虚拟显示器真的上线（实测 1 秒内），没上线就放弃，绝不在没有替身时断开
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline, !plan.allSatisfy({ Self.online().contains($0.v.displayID) }) { usleep(20_000) }
            guard !plan.isEmpty, wantDetached, plan.allSatisfy({ Self.online().contains($0.v.displayID) }) else {
                if debugInput { print("detach aborted (virtual not online or woke meanwhile)") }
                DispatchQueue.main.async { done(false) }; return
            }
            var c: CGDisplayConfigRef?
            CGBeginDisplayConfiguration(&c)
            startGuard(plan.map(\.id))                 // 先起看守，再断开
            for p in plan {
                CGConfigureDisplayOrigin(c, p.v.displayID, Int32(p.origin.x), Int32(p.origin.y))
                _ = PRConfigureDisplayEnabled(c!, p.id, false)
            }
            let ok = CGCompleteDisplayConfiguration(c, .forAppOnly) == .success
            if !ok { stopGuard() }
            if ok {
                virtuals = plan.map(\.v)
                lock.lock(); _detached = plan.map(\.id); lock.unlock()
            }
            standbyLog.notice("panel detach ok=\(ok, privacy: .public)")
            if debugInput { print(String(format: "panel detach ok=%d %.2fs", ok ? 1 : 0, Date().timeIntervalSince(t))) }
            if !wantDetached { reattachOnQueue() }      // 断开途中用户回来了：马上接回
            DispatchQueue.main.async { done(ok && self.wantDetached) }
        }
    }

    /// done 在主线程回调：显示器已接回（系统报告 active）
    func reattach(done: @escaping () -> Void) {
        wantDetached = false
        q.async { [self] in
            // 真实显示器一上线就开始渐亮；撤替身在后面做（停用替身偶尔被系统卡住约 10 秒，等其他 App 确认换屏）
            reattachOnQueue(onRealActive: { DispatchQueue.main.async(execute: done) })
        }
    }

    /// 断开状态已经被外界打破（真实显示器又亮了）：接回并撤掉替身，全部做完才在主线程回调
    func settle(done: @escaping () -> Void) {
        wantDetached = false
        q.async { [self] in
            reattachOnQueue()
            DispatchQueue.main.async(execute: done)
        }
    }

    /// 退出 App 时同步接回
    func reattachNow() {
        wantDetached = false
        q.sync { reattachOnQueue() }
    }

    private func reattachOnQueue(onRealActive: (() -> Void)? = nil) {
        lock.lock(); let ids = _detached; lock.unlock()
        guard !ids.isEmpty else { virtuals.removeAll(); onRealActive?(); return }
        let t = Date()
        // 接回分三步（2026-12-13）：① 启用真实显示器，等它上线（这时就开始渐亮）；② 单独一次配置停用替身，
        // 窗口由系统正常搬回真实显示器，各 App 收到换屏通知；③ 销毁已停用的替身，不再改变布局。
        // 以前 ① 之后直接销毁仍在用的替身：AppKit 报「layout change without notification」，
        // IINA 还在查已销毁的替身，接回后画面会静止。
        // 不能把 ① ② 合成一次配置：同时停用唯一在用的替身，实测 XDR 没被启用、只剩系统的 1920×1080 占位屏（黑屏）。
        var c: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&c)
        for id in ids { _ = PRConfigureDisplayEnabled(c!, id, true) }
        CGCompleteDisplayConfiguration(c, .forAppOnly)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !ids.allSatisfy({ CGDisplayIsActive($0) != 0 }) { usleep(10_000) }
        if debugInput { print(String(format: "panel reattach: real active=%d at %.2fs", ids.allSatisfy({ CGDisplayIsActive($0) != 0 }) ? 1 : 0, Date().timeIntervalSince(t))) }
        if !ids.allSatisfy({ CGDisplayIsActive($0) != 0 }) {
            // 保险：没上线就永久启用（和看守进程同一招），绝不让屏幕黑着回不来
            Self.enablePermanently(ids)
            let d2 = Date().addingTimeInterval(5)
            while Date() < d2, !ids.allSatisfy({ CGDisplayIsActive($0) != 0 }) { usleep(10_000) }
        }
        onRealActive?()
        if ids.allSatisfy({ CGDisplayIsActive($0) != 0 }), !virtuals.isEmpty {
            var c2: CGDisplayConfigRef?
            CGBeginDisplayConfiguration(&c2)
            for v in virtuals { _ = PRConfigureDisplayEnabled(c2!, v.displayID, false) }
            CGCompleteDisplayConfiguration(c2, .forAppOnly)
            let d3 = Date().addingTimeInterval(2)
            while Date() < d3, virtuals.contains(where: { CGDisplayIsActive($0.displayID) != 0 }) { usleep(10_000) }
            if debugInput { print(String(format: "panel reattach: virtual off at %.2fs", Date().timeIntervalSince(t))) }
        }
        virtuals.removeAll()
        lock.lock(); _detached = []; lock.unlock()
        stopGuard()
        standbyLog.notice("panel reattached")
        if debugInput { print(String(format: "panel reattach %.2fs", Date().timeIntervalSince(t))) }
    }
}

// MARK: - 黑屏引擎
final class Blackout: ObservableObject {
    static let shared = Blackout()
    @Published private(set) var active = false

    private var targets: [CGDirectDisplayID] = []
    private var reapplyTimer: Timer?
    private var fadeTimer: Timer?
    private var fading = false
    private var waking = false
    private var previewing = false
    private var level: Float = 1            // 1 = 正常画面，0 = 全黑
    private var startedAt: Date?
    private(set) var armedAt = Date.distantFuture
    private let d = UserDefaults.standard

    static func displays() -> [(id: CGDirectDisplayID, name: String)] {
        NSScreen.screens.compactMap { s in
            guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return (n, s.localizedName)
        }
    }
    private func targetIDs() -> [CGDirectDisplayID] {
        let all = Blackout.displays()
        let hit = all.filter { $0.name == Settings.shared.displayName }.map(\.id)
        return hit.isEmpty ? all.prefix(1).map(\.id) : hit
    }
    private var savedBrightness: Float {
        let v = d.float(forKey: "savedBrightness"); return v > 0.01 ? v : 0.6
    }

    /// 上次异常退出时亮度停在 0：启动时恢复
    func recoverIfNeeded() {
        guard d.bool(forKey: "wasActive") else { return }
        if Backlight.available { for id in targetIDs() { Backlight.set(id, savedBrightness) } }
        CGDisplayRestoreColorSyncSettings()
        d.set(false, forKey: "wasActive")
    }

    func toggle() {
        if waking { redarken() } else if active { wake() } else { start() }
    }

    /// 正在渐亮时又按了快捷键：掉头重新变黑
    private func redarken() {
        guard active, waking else { return }
        waking = false
        armedAt = Date().addingTimeInterval(Settings.shared.fadeOutDuration + Settings.shared.wakeGrace)
        animate(to: 0, duration: Settings.shared.fadeOutDuration) { [weak self] in
            guard let self else { return }
            self.applyBlack()
            self.reapplyTimer?.invalidate()
            self.reapplyTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.applyBlack() }
            self.darkSince = Date()
        }
    }

    // MARK: 黑屏
    func start() {
        guard !active else { return }
        targets = targetIDs()
        guard !targets.isEmpty else { NSSound.beep(); return }
        if let b = targets.first.flatMap(Backlight.get), b > 0.01 { d.set(b, forKey: "savedBrightness") }
        d.set(true, forKey: "wasActive")
        active = true
        level = 1
        startedAt = Date()
        let s = Settings.shared
        if s.keepAwake { KeepAwake.shared.begin() }
        // 按完快捷键松手、手离开鼠标的余波不算：渐暗结束后再过「忽略时间」才开始监听
        armedAt = Date().addingTimeInterval(s.fadeOutDuration + s.wakeGrace)
        animate(to: 0, duration: s.fadeOutDuration) { [weak self] in
            guard let self else { return }
            self.applyBlack()
            // ColorSync / 夜览 / 显示器重新配置可能重置 gamma，持续重新施加
            self.reapplyTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.applyBlack() }
            self.darkSince = Date()
        }
    }

    /// 全黑之后把刷新率降到最低；预览过渡只黑 1 秒，不降
    private func lowerRefresh() {
        guard !previewing else { return }
        RefreshSaver.shared.lower(targets) { [weak self] in
            guard let self, self.active, !self.fading else { return }
            for id in self.targets { CGSetDisplayTransferByFormula(id, 0, 0, 1, 0, 0, 1, 0, 0, 1) }
        }
    }

    private var detaching = false
    private func detachPanel() {
        detaching = true
        PanelDetach.shared.detach(targets) { [weak self] ok in
            guard let self else { return }
            self.detaching = false
            // 没断开成功（虚拟显示器没起来等）：继续用全黑，过几分钟再试。
            // 2026-12-22 改：以前失败一次就整晚不再试，显示器会一直带着视频信号全功率待命。
            if !ok, self.active, !self.waking {
                standbyLog.notice("detach failed, retry in \(Int(PanelDetach.retryDelay), privacy: .public)s")
                self.darkSince = Date().addingTimeInterval(PanelDetach.retryDelay - PanelDetach.delay)
            }
        }
    }

    // MARK: 断开期间守着显示器（2026-12-22 加）
    // 断开后显示器可能被系统或别的程序重新启用（重新插线、显示器断电再来电、BetterDisplay 之类），
    // 以前断开后就不再检查，它会亮着桌面一直到有人回来。现在每秒看一次，连续两次都亮着就先压黑，再重新走一遍断开。
    private var litTicks = 0
    private var repairing = false
    /// 断开期间又亮起来的目标显示器（重新插线后显示器号可能变，所以也按名字找）
    private func litTargets() -> [CGDirectDisplayID] {
        let named = Blackout.displays().filter { $0.name == Settings.shared.displayName }.map(\.id)
        return Set(targets + named).filter { CGDisplayIsActive($0) != 0 }
    }
    private func watchDetached() {
        guard !repairing else { return }
        let lit = litTargets()
        guard !lit.isEmpty else { litTicks = 0; return }
        blacken(lit)
        litTicks += 1
        guard litTicks >= 2 else { return }
        litTicks = 0
        repairing = true
        standbyLog.notice("display came back during standby, detaching again")
        targets = Array(Set(targets + lit))   // 旧显示器号留着无妨：断开时只处理亮着的
        // 先把旧的断开状态收拾干净（接回、撤替身），回到「全黑」阶段，再按正常流程断开
        PanelDetach.shared.settle { [weak self] in
            guard let self else { return }
            self.repairing = false
            guard self.active, !self.waking else { return }
            self.darkSince = Date().addingTimeInterval(PanelDetach.settleDelay - PanelDetach.delay)
            self.applyBlack()
        }
    }
    private func blacken(_ ids: [CGDirectDisplayID]) {
        for id in ids {
            Backlight.set(id, 0)                                          // 背光调到最低
            CGSetDisplayTransferByFormula(id, 0, 0, 1, 0, 0, 1, 0, 0, 1)  // 画面输出全黑 → mini-LED 分区熄灭
        }
    }

    private var reapplyCount = 0
    private var darkSince: Date?
    private func applyBlack() {
        guard active, !fading else { return }
        // 切回 120 Hz 要约 2 秒（显示器重新握手，软件压不下去），所以黑屏满一段时间才降：
        // 短暂离开回来唤醒不受影响，长时间黑屏才换省电。之后每 10 秒复查一次。
        reapplyCount += 1
        if PanelDetach.enabled {
            if repairing { blacken(targets); return }
            if PanelDetach.shared.isDetached { watchDetached(); return }   // 显示器已待机：只确认它没有自己亮起来
            if !detaching, !previewing, let t = darkSince, Date().timeIntervalSince(t) >= PanelDetach.delay { detachPanel() }
        } else if reapplyCount % 10 == 0, let t = darkSince, Date().timeIntervalSince(t) >= RefreshSaver.delay { lowerRefresh() }
        blacken(targets)
    }

    // MARK: 恢复
    func wake() {
        // 已在渐亮：不要因为手还在动就反复从头开始（以前每次移动都重启动画，越动越慢）
        guard active, !waking else { return }
        waking = true
        repairing = false; litTicks = 0
        if debugInput { print("WAKE from:\n" + Thread.callStackSymbols.prefix(6).joined(separator: "\n")) }
        reapplyTimer?.invalidate(); reapplyTimer = nil
        darkSince = nil
        RefreshSaver.shared.restore()      // 后台恢复原刷新率，和渐亮同时进行
        if PanelDetach.shared.isDetached || detaching {
            // 显示器在待机：先接回，再从全黑渐亮（接回后 gamma 可能被重置，先压回全黑免得闪一下）
            PanelDetach.shared.reattach { [weak self] in
                guard let self, self.active, self.waking else { return }
                for id in self.targets { CGSetDisplayTransferByFormula(id, 0, 0, 1, 0, 0, 1, 0, 0, 1) }
                self.animate(to: 1, duration: Settings.shared.fadeInDuration) { [weak self] in self?.finish() }
            }
            return
        }
        animate(to: 1, duration: Settings.shared.fadeInDuration) { [weak self] in self?.finish() }
    }

    /// 立即恢复（退出 App 时）
    func wakeNow() {
        PanelDetach.shared.reattachNow()
        guard active else { return }
        reapplyTimer?.invalidate(); fadeTimer?.invalidate(); fading = false
        finish()
    }

    private func finish() {
        RefreshSaver.shared.restore()
        if PanelDetach.shared.isDetached { PanelDetach.shared.reattach {} }   // 兜底：任何结束路径都接回
        darkSince = nil
        previewing = false
        CGDisplayRestoreColorSyncSettings()
        if Backlight.available { for id in targets { Backlight.set(id, savedBrightness) } }
        d.set(false, forKey: "wasActive")
        if let s = startedAt { Settings.shared.totalDarkSeconds += Date().timeIntervalSince(s) }
        startedAt = nil
        KeepAwake.shared.end()
        level = 1
        active = false
        waking = false
        armedAt = .distantFuture
    }

    /// 由真实输入触发唤醒
    func realInputDetected() {
        // 关了自动恢复但没有可用快捷键时仍然允许，避免屏幕黑着无法恢复
        guard active, Settings.shared.wakeOnInput || !HotKeys.shared.hasWorkingShortcut, Date() >= armedAt else { return }
        wake()
    }

    // MARK: 渐变（ease-in-out，中途反向时按剩余距离缩短时间）
    private func animate(to goal: Float, duration: Double, done: @escaping () -> Void) {
        fadeTimer?.invalidate()
        fading = true
        let from = level, bright = savedBrightness, start = Date()
        let dur = duration * Double(abs(goal - from))
        // 点亮：背光立刻回到原亮度，只渐变画面；曲线先快后慢，手一碰就能看到画面出来。
        // 熄灭：背光和画面一起渐暗，曲线两头缓。
        let waking = goal > from
        if waking, Backlight.available { for id in targets { Backlight.set(id, bright) } }
        let step: () -> Bool = { [weak self] in
            guard let self else { return true }
            let p = dur <= 0.001 ? 1 : min(1, Date().timeIntervalSince(start) / dur)
            let e = Float(waking ? 1 - pow(1 - p, 3) : (p < 0.5 ? 2 * p * p : 1 - pow(-2 * p + 2, 2) / 2))
            self.level = from + (goal - from) * e
            let l = self.level
            for id in self.targets {
                CGSetDisplayTransferByFormula(id, 0, l, 1, 0, l, 1, 0, l, 1)
                if !waking, Backlight.available { Backlight.set(id, bright * l) }
            }
            return p >= 1
        }
        if step() { fading = false; done(); return }
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] t in
            if step() { t.invalidate(); self?.fadeTimer = nil; self?.fading = false; done() }
        }
        RunLoop.main.add(t, forMode: .common)
        fadeTimer = t
    }

    /// 设置页「预览过渡」：渐暗 → 停 1 秒 → 渐亮
    func preview() {
        guard !active else { return }
        previewing = true
        start()
        armedAt = .distantFuture
        DispatchQueue.main.asyncAfter(deadline: .now() + Settings.shared.fadeOutDuration + 1.0) { [weak self] in self?.wake() }
    }
}
