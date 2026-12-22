import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SystemConfiguration
import IOKit.pwr_mgt
import IOKit.hid

// MARK: - 真实输入监听
// 真实的鼠标 / 键盘 / 触控板事件 eventSourceUnixProcessID == 0；
// 软件模拟的（AI 点击、移动、打字）带着发出它的进程号 → 不算。
// 需要「输入监控」权限才能收到其他 App 的事件；没有权限时退回 HID 空闲计时。
let debugInput = ProcessInfo.processInfo.environment["PR_DEBUG"] != nil

final class RealInput: ObservableObject {
    static let shared = RealInput()
    @Published private(set) var hasPermission = CGPreflightListenEventAccess()
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapDisabledChecks = 0
    /// 没有「输入监控」权限时用的全局鼠标监听（系统允许，无需权限；键盘需要权限才收得到）
    private var mouseMonitor: Any?
    private var permTimer: Timer?
    private var lockedFallbackTimer: Timer?
    private(set) var lastRealAt = Date()
    private(set) var lastRealLoc = CGPoint(x: -99_999, y: -99_999)
    /// 最近一次被程序（AI）移动光标的时间
    private(set) var lastFakeMoveAt = Date.distantPast
    /// 锁屏（屏保要求密码、⌃⌘Q 等）期间监听可能收不到事件，改用 HID 空闲计时兜底
    private(set) var screenLocked = false

    // —— 只用来推迟「自动黑屏」的宽松记录：宁可多算，绝不能漏算（2026-11-29 用户在用键盘修图时被黑屏）——
    /// 最近一次有人在用（事件监听确认的真实输入，或物理设备直接发来的信号，两条路任一条即可）
    private(set) var lastActivityAt = Date()
    /// 最近一次亲手按键
    private(set) var lastKeyAt = Date.distantPast
    /// 事件监听最近一次收到任何事件（含 AI 模拟的），用来判断监听是否还活着
    private var lastTapEventAt = Date()
    var secondsSinceActivity: Double { Date().timeIntervalSince(lastActivityAt) }
    var secondsSinceKey: Double { Date().timeIntervalSince(lastKeyAt) }
    /// 事件监听在工作（能看到键盘）；没有它时自动黑屏改看系统空闲时间
    var seesKeyboard: Bool { tap != nil }

    func noteActivity(key: Bool = false) {
        lastActivityAt = Date()
        if key { lastKeyAt = lastActivityAt }
    }

    /// 兜底：系统说刚刚有输入，但事件监听和物理设备监听都没看到 → 我们的监听瞎了，按「有人在用」算。
    /// AI 的模拟事件会被事件监听看到（记在 lastTapEventAt），不会走到这里。
    func countUnseenSystemInput() {
        let sys = Self.hidIdle()
        guard sys < 3 else { return }
        let now = Date()
        let slack = sys + 1.5
        if now.timeIntervalSince(lastTapEventAt) > slack, now.timeIntervalSince(PhysicalHID.shared.lastActiveAt) > slack {
            if debugInput { print("system input unseen by tap and HID → counted as activity") }
            noteActivity(key: true)
        }
    }

    private static let moveTypes: Set<CGEventType> = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    private static let livenessOnly: Set<CGEventType> = [.keyUp, .flagsChanged, .leftMouseUp, .rightMouseUp, .otherMouseUp]

    func start() {
        PhysicalHID.shared.start()
        refresh()
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.screenLocked = true }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.screenLocked = false }
        permTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        // 只在锁屏时用 HID 空闲计时兜底（锁屏时 AI 无法操作，且用户需要看到登录界面）。
        // 平时绝不用它：AI 的模拟事件也会重置这个计时，会误点亮屏幕。
        lockedFallbackTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let b = Blackout.shared
            guard b.active else { return }
            if self.screenLocked {
                if Self.hidIdle() < Date().timeIntervalSince(b.armedAt) { b.realInputDetected() }
                return
            }
            // 兜底唤醒（2026-11-29 加，屏幕绝不能黑着叫不醒）：系统说刚有输入（0.05–0.3 秒前），
            // 而事件监听在那前后没看到任何程序模拟的事件 → 只能是人碰的，不管是哪种设备、走哪条驱动。
            // 2026-12-04 收紧（用户反馈仍被别的 AI 点亮）：
            // · 自称硬件（进程号 0）却没有物理设备信号的事件，以前在这里被直接当成真人，等于绕过了物理设备二次确认；
            //   现在它们和带进程号的模拟事件一样，会让兜底让路（lastUnconfirmedAt）。
            // · 事件监听被系统停用或刚重建的那段时间里看不见 AI 的事件，这时不能兜底（tapGapAt）。
            let sys = Self.hidIdle(), now = Date()
            guard sys >= 0.05, sys < 0.3 else { return }
            let quiet = sys + 0.4
            guard let t = self.tap, CGEvent.tapIsEnabled(tap: t), now.timeIntervalSince(self.tapGapAt) > quiet + 1 else {
                if debugInput { print("fallback skipped: event tap not watching") }
                return
            }
            if now.timeIntervalSince(self.lastSyntheticAt) > quiet, now.timeIntervalSince(self.lastUnconfirmedAt) > quiet {
                if debugInput { print("fallback wake: system input \(sys)s ago, no synthetic event near it") }
                b.realInputDetected()
            }
        }
    }

    func requestPermission() {
        CGRequestListenEventAccess()
        refresh()
    }

    func refresh() {
        let ok = CGPreflightListenEventAccess()
        if ok != hasPermission { hasPermission = ok }
        // 事件监听可能被系统悄悄停用（睡眠唤醒、主线程卡顿后）：每 2 秒体检，停了就重开，重开不了就重建
        if let t = tap, !CGEvent.tapIsEnabled(tap: t) {
            tapGapAt = Date()
            tapDisabledChecks += 1
            if debugInput { print("event tap found disabled (\(tapDisabledChecks))") }
            if tapDisabledChecks < 2 {
                CGEvent.tapEnable(tap: t, enable: true)
            } else {
                if let src = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
                CFMachPortInvalidate(t); tap = nil; tapSource = nil; tapDisabledChecks = 0
            }
        } else { tapDisabledChecks = 0 }
        if ok && tap == nil { createTap() }
        if ok { PhysicalHID.shared.start() }
        if tap != nil {
            if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        } else if mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [
                .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .swipe, .magnify, .rotate
            ]) { e in
                guard let cg = e.cgEvent else { return }
                RealInput.shared.process(cg.type, cg)
            }
        }
    }

    static func hidIdle() -> Double {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// 距离用户最后一次亲手操作过去了多少秒（只算真实硬件输入）
    var secondsSinceRealInput: Double { Date().timeIntervalSince(lastRealAt) }
    /// 鼠标总能区分（无权限时用全局鼠标监听）；键盘需要「输入监控」
    var canTellApart: Bool { tap != nil || mouseMonitor != nil }

    /// 真实硬件事件 eventSourceUnixProcessID == 0；AI 等程序模拟的事件带着发出它的进程号
    fileprivate func process(_ type: CGEventType, _ event: CGEvent) {
        lastTapEventAt = Date()
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        // 数位板、鼠标厂商的驱动会接管设备、用自己的进程重新发事件（实测 Wacom_IOManager）：这也是人手在动
        let fromDriver = pid != 0 && Self.isDeviceDriver(pid_t(pid))
        if pid != 0 && !fromDriver { lastSyntheticAt = Date() }
        // 松键、松鼠标、修饰键只用来确认监听还活着，不参与唤醒判断
        guard !Self.livenessOnly.contains(type) else { return }
        guard pid == 0 || fromDriver else {
            if debugInput { print("synthetic input ignored type=\(type.rawValue) pid=\(pid)") }
            if Self.moveTypes.contains(type) { lastFakeMoveAt = Date() }
            return
        }
        if fromDriver { markReal(type, event.location); return }
        // 第二道关：事件自称来自硬件，还得物理设备（USB / 蓝牙键鼠、触控板）真的发过信号。
        // 有些 AI 工具的模拟事件不带进程号，靠这一条拦下。设备信号可能比事件晚到，稍等再判断一次。
        let loc = event.location
        // 触控板手势事件（类型 29）只有多点触控硬件发得出来，程序模拟不了：它本身就是物理信号。
        // 2026-11-29 实测妙控板的触摸在 IOHIDManager 里收不到，键盘一被看到（everSeen）后触控板的事件就全被拦下，
        // 既不能唤醒也触发不了触发角。
        if type.rawValue == 29 { PhysicalHID.shared.touchGestureSeen(); physicalSignal() }
        if PhysicalHID.shared.recentlyActive { markReal(type, loc); return }
        // 设备信号还没到：先记下，信号一到（0.5 秒内）立即确认，不再固定等待
        pending = (Date(), type, loc)
        lastUnconfirmedAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let p = self.pending, Date().timeIntervalSince(p.at) >= 0.5 else { return }
            self.pending = nil
            if PhysicalHID.shared.recentlyActive { self.markReal(p.type, p.loc) }
            else if debugInput { print("pid0 but no physical HID → ignored type=\(p.type.rawValue)") }
        }
    }

    /// 最近一次程序（AI 等）模拟的事件
    private(set) var lastSyntheticAt = Date.distantPast
    /// 最近一次自称硬件（进程号 0）、还没被物理设备信号确认的事件
    private var lastUnconfirmedAt = Date.distantPast
    /// 事件监听最近一次停用 / 重建的时间：这之后不久看不全事件，兜底唤醒要让路
    private var tapGapAt = Date.distantPast
    private var driverPids: [pid_t: Bool] = [:]
    /// 输入设备厂商的驱动 / 改键程序：按程序名和所在 .app 的名字认（不看上层文件夹），不绑定具体型号。
    /// 2026-12-04 改：以前按整条路径模糊匹配，「logi」会误中 loginwindow、LoginItems、Technologies 等，
    /// 装在这类路径下的任何程序发的模拟事件都会被当成真人。
    private static let driverHints = ["wacom", "tabletdriver", "pentablet", "huion", "xp-pen", "xppen", "ugee", "gaomon", "veikk",
                                      "logioptions", "logimgr", "lghub", "logitech", "karabiner", "3dconnexion", "3dx",
                                      "steermouse", "bettermouse", "linearmouse", "razer", "kensington"]
    private static func isDeviceDriver(_ pid: pid_t) -> Bool {
        let me = RealInput.shared
        if let known = me.driverPids[pid] { return known }
        var buf = [CChar](repeating: 0, count: 4096)
        let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf).lowercased() : ""
        let parts = path.split(separator: "/")
        let names = parts.filter { $0.hasSuffix(".app") || $0.hasSuffix(".dext") } + parts.suffix(1)
        let yes = names.contains { n in driverHints.contains { n.contains($0) } }
        if me.driverPids.count > 500 { me.driverPids.removeAll() }
        me.driverPids[pid] = yes
        if debugInput { print("event source pid=\(pid) \(path) → \(yes ? "device driver (real)" : "program (ignored)")") }
        return yes
    }

    /// 自称来自硬件、正在等物理设备信号确认的事件
    private var pending: (at: Date, type: CGEventType, loc: CGPoint)?

    /// 物理设备刚发来信号：确认 0.5 秒内等待中的事件
    fileprivate func physicalSignal() {
        guard let p = pending else { return }
        pending = nil
        if Date().timeIntervalSince(p.at) < 0.5 { markReal(p.type, p.loc) }
    }

    private func markReal(_ type: CGEventType, _ loc: CGPoint) {
        if debugInput { print("real input type=\(type.rawValue) active=\(Blackout.shared.active)") }
        lastRealAt = Date()
        noteActivity(key: type == .keyDown)
        if Self.moveTypes.contains(type) { lastRealLoc = loc }
        if Blackout.shared.active { Blackout.shared.realInputDetected() }
    }

    private func createTap() {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown]
                                    + Array(Self.livenessOnly)
        var mask: CGEventMask = types.reduce(0) { $0 | (1 << $1.rawValue) }
        mask |= (1 << 29) // 触控板手势
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                eventsOfInterest: mask, callback: { _, type, event, _ in
            let me = RealInput.shared
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                me.tapGapAt = Date()
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
            } else {
                me.process(type, event)
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: nil)
        if let tap {
            tapGapAt = Date()
            tapSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        }
    }
}

// MARK: - 物理输入设备
/// 直接监听物理键盘、鼠标、触控板（IOHIDManager）。软件模拟的事件不经过这些设备；
/// 按设备类型匹配（任何品牌的鼠标、轨迹球、键盘、触控板、数位板、触摸屏、媒体键），连接方式不限（USB、蓝牙、内建）。
/// 虚拟设备（Transport = Virtual，如 Logi Options+ 的改键键盘）不算，它们的原始按键仍会从真实设备上报；
/// 例外：Karabiner 会独占真实键盘、改由它的虚拟键盘发出，所以算真人。
/// 兜底：需要「输入监控」权限；拿不到设备，或启动后从没收到过任何物理信号（设备被别的软件独占、看不到），
/// 都退回只看进程号，保证任何人都能唤醒。
final class PhysicalHID {
    static let shared = PhysicalHID()
    private var manager: IOHIDManager?
    private(set) var working = false
    private(set) var lastActiveAt = Date.distantPast
    /// 启动后收到过物理信号，说明这台电脑的设备看得见，才启用这道检查
    private var everSeen = false

    /// 最近 0.5 秒内物理设备有输入；监听不可用时视为通过
    var recentlyActive: Bool { !working || !everSeen || Date().timeIntervalSince(lastActiveAt) < 0.5 || keyHeld }

    /// 系统事件里出现了触控板手势：等同于物理设备信号
    func touchGestureSeen() { lastActiveAt = Date() }

    /// 正按住没松开的键。按住方向键连续翻片时设备只在按下那一刻发一次信号，
    /// 之后系统的连发事件也得算亲手操作（以前 0.5 秒后就不算了）。
    private var heldKeys: Set<UInt64> = []
    private var lastKeyDownAt = Date.distantPast
    /// 漏掉松键信号时最多信 2 分钟，免得一直当作按着
    private var keyHeld: Bool { !heldKeys.isEmpty && Date().timeIntervalSince(lastKeyDownAt) < 120 }

    func start() {
        guard !working else { return }
        if let m = manager { IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone)); manager = nil }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [[String: Int]] = [
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Mouse],
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Pointer],
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard],
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: kHIDUsage_Dig_TouchPad],
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keypad],
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: kHIDUsage_Dig_Digitizer],   // 数位板
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: kHIDUsage_Dig_Pen],         // 手写笔
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: kHIDUsage_Dig_TouchScreen], // 触摸屏
            [kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer, kIOHIDDeviceUsageKey: 0x0C],                      // 妙控板多点触控
            [kIOHIDDeviceUsagePageKey: kHIDPage_Consumer, kIOHIDDeviceUsageKey: kHIDUsage_Csmr_ConsumerControl], // 媒体键、遥控器
        ]
        IOHIDManagerSetDeviceMatchingMultiple(m, match as CFArray)
        IOHIDManagerRegisterInputValueCallback(m, { _, _, _, value in
            PhysicalHID.shared.handle(value)
        }, nil)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = m
        let devices = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>) ?? []
        let physical = devices.filter { !Self.isVirtual($0) }
        working = r == kIOReturnSuccess && !physical.isEmpty
        if debugInput {
            print("PhysicalHID open=\(String(r, radix: 16)) devices=\(devices.count) physical=\(physical.count) working=\(working)")
            for d in devices { print("  HID", Self.prop(d, kIOHIDProductKey) ?? "?", Self.prop(d, kIOHIDTransportKey) ?? "?") }
        }
    }

    private static func prop(_ d: IOHIDDevice, _ k: String) -> String? {
        IOHIDDeviceGetProperty(d, k as CFString) as? String
    }
    private static func isVirtual(_ d: IOHIDDevice) -> Bool {
        let t = (prop(d, kIOHIDTransportKey) ?? "").lowercased()
        guard t.contains("virtual") else { return false }   // 没写连接方式的（部分内建设备）按真实设备算
        let name = ((prop(d, kIOHIDProductKey) ?? "") + (prop(d, kIOHIDManufacturerKey) ?? "")).lowercased()
        return !name.contains("karabiner")
    }

    /// 设备分类缓存（每秒可能上百次回调，避免反复读设备属性）
    private struct Kind { let virtual: Bool; let touchpad: Bool }
    private var kinds: [IOHIDDevice: Kind] = [:]
    private func kind(_ d: IOHIDDevice) -> Kind {
        if let k = kinds[d] { return k }
        let pairs = (IOHIDDeviceGetProperty(d, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Int]]) ?? []
        let touchpad = pairs.contains { $0[kIOHIDDeviceUsagePageKey] == kHIDPage_Digitizer
            && [kHIDUsage_Dig_TouchPad, 0x0C].contains($0[kIOHIDDeviceUsageKey] ?? -1) }
        let k = Kind(virtual: Self.isVirtual(d), touchpad: touchpad)
        kinds[d] = k
        return k
    }
    /// 移动 / 触控类信号的时间（连续两次才直接唤醒，过滤单次抖动）
    private var lastMotionAt = Date.distantPast
    /// 鼠标相对位移的累计窗口（过滤传感器抖动）
    private var motionWindowAt = Date.distantPast
    private var motionSum = 0
    private static let minMotion = 6

    private func handle(_ value: IOHIDValue) {
        let el = IOHIDValueGetElement(value)
        let device = IOHIDElementGetDevice(el)
        let k = kind(device)
        guard !k.virtual else { return }
        let page = Int(IOHIDElementGetUsagePage(el))
        // 妙控板 / 内建触控板的触摸只走苹果自定义页（0xFF00 多点触控数据），不走通用移动页
        let touch = k.touchpad && page == 0xFF00
        // 只认按键、移动、滚动、触控；忽略其他厂商自定义的周期性上报
        guard touch || [kHIDPage_GenericDesktop, kHIDPage_KeyboardOrKeypad, kHIDPage_Button, kHIDPage_Digitizer, kHIDPage_Consumer].contains(page) else { return }
        let now = Date()
        if page == kHIDPage_KeyboardOrKeypad {
            let usage = UInt64(IOHIDElementGetUsage(el))
            let id = UInt64(UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque().hashValue)) << 16 | (usage & 0xFFFF)
            if IOHIDValueGetIntegerValue(value) != 0, usage >= 4, usage <= 0xE7 { heldKeys.insert(id); lastKeyDownAt = now }
            else { heldKeys.remove(id) }
        }
        if touch { guard IOHIDValueGetLength(value) > 0 else { return } }
        else { guard IOHIDValueGetIntegerValue(value) != 0 else { return } }
        // 鼠标传感器抖动（2026-12-04 实测：用户没碰，Razer DeathAdder V3 每隔几秒自己报一次 ±1 的位移，
        // 黑屏时次次被它点亮）：相对位移在 0.25 秒内累计够 minMotion 才算有人在动。手轻轻一推就有几十个计数。
        let usage = Int(IOHIDElementGetUsage(el))
        if page == kHIDPage_GenericDesktop, IOHIDElementIsRelative(el), usage == kHIDUsage_GD_X || usage == kHIDUsage_GD_Y {
            if now.timeIntervalSince(motionWindowAt) > 0.25 { motionWindowAt = now; motionSum = 0 }
            motionSum += abs(Int(IOHIDValueGetIntegerValue(value)))
            guard motionSum >= Self.minMotion else {
                everSeen = true   // 抖动也说明设备看得见：否则重启后、亲手碰之前，抖动出的光标移动会被当成真人
                if debugInput { print("HID jitter ignored from \(Self.prop(device, kIOHIDProductKey) ?? "?") sum=\(motionSum)") }
                return
            }
        }
        lastActiveAt = now
        // 物理设备的信号本身就是「有人在用」：直接推迟自动黑屏，不依赖事件监听那条路
        RealInput.shared.noteActivity(key: page == kHIDPage_KeyboardOrKeypad)
        if debugInput, page == kHIDPage_KeyboardOrKeypad {
            print("HID key signal from \(Self.prop(device, kIOHIDProductKey) ?? "?") usage=\(IOHIDElementGetUsage(el)) value=\(IOHIDValueGetIntegerValue(value))")
        }
        if !everSeen { everSeen = true; if debugInput { print("PhysicalHID first signal from", Self.prop(device, kIOHIDProductKey) ?? "?") } }
        RealInput.shared.physicalSignal()
        guard Blackout.shared.active else { return }
        // 物理设备的信号软件模拟不出来，本身就证明是真人：直接唤醒，不必等系统事件
        if page == kHIDPage_KeyboardOrKeypad || page == kHIDPage_Button {
            Blackout.shared.realInputDetected()
        } else if page != kHIDPage_Consumer {
            if now.timeIntervalSince(lastMotionAt) < 0.3 { Blackout.shared.realInputDetected() }
            lastMotionAt = now
        }
    }
}

// MARK: - 触发角：亲手把鼠标移到角落停一会 → 黑屏
final class HotCorner {
    static let shared = HotCorner()
    private var timer: Timer?
    private var enteredAt: Date?
    private var arrivedAt: Date?     // 光标进入角落的时间
    private var needsLeave = false   // 触发过或被否决后，必须先离开角落再回来才能触发

    func start() {
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 只有「亲手把鼠标移到角落并停住」那一次才触发；光标一直停在角落不会反复触发。
    /// 2026-11-29 修：以前 needsLeave 会被「光标不是亲手移的」这个瞬时判断清掉（比如数位板驱动、AI 发了一次模拟移动），
    /// 光标停在角落时就会再次黑屏，哪怕用户正在打字。现在只有光标真的离开角落才清。
    private func tick() {
        let s = Settings.shared
        guard s.hotCorner != .off else { enteredAt = nil; arrivedAt = nil; return }
        guard Self.isInCorner(NSEvent.mouseLocation, s.hotCorner, display: s.displayName) else {
            enteredAt = nil; arrivedAt = nil; needsLeave = false; return
        }
        if needsLeave { return }
        func veto(_ why: String = "") {
            if debugInput, !why.isEmpty { print("corner veto: \(why)") }
            needsLeave = true; enteredAt = nil
        }
        // 黑屏时光标就在角落（快捷键 / 定时触发的）：唤醒后不能马上又黑
        if Blackout.shared.active { veto("already black"); return }
        let now = Date()
        if arrivedAt == nil { arrivedAt = now; if debugInput { print("corner arrived") } }
        // 正在用键盘：不触发（到达前 0.5 秒内或停留期间按过键）
        if RealInput.shared.lastKeyAt > arrivedAt!.addingTimeInterval(-0.5) { veto("key \(RealInput.shared.secondsSinceKey)s ago"); return }
        if enteredAt == nil {
            // 真实移动的确认可能晚到一点，最多等 1 秒；等不到说明不是亲手移过来的
            if cursorFromRealMove() { enteredAt = arrivedAt }
            else { if now.timeIntervalSince(arrivedAt!) > 1 { veto("not a real move: \(realMoveDebug())") }; return }
        } else if !cursorFromRealMove() { veto("moved by program during dwell: \(realMoveDebug())"); return }
        if now.timeIntervalSince(enteredAt!) >= s.cornerDelay {
            veto()
            Blackout.shared.start()
        }
    }

    private func realMoveDebug() -> String {
        let r = RealInput.shared
        let cur = CGEvent(source: nil)?.location ?? .zero
        return "cur=\(cur) lastReal=\(r.lastRealLoc) fakeMove=\(Date().timeIntervalSince(r.lastFakeMoveAt))s ago"
    }

    /// 光标当前位置必须就是最后一次真实鼠标移动的位置；AI 模拟移动或瞬移过去的对不上
    private func cursorFromRealMove() -> Bool {
        let r = RealInput.shared
        guard r.canTellApart else { return true }
        // AI 刚把光标瞬移过来：这时真人哪怕轻碰一下鼠标也不算「亲手移到角落」
        guard Date().timeIntervalSince(r.lastFakeMoveAt) > 1.0 else { return false }
        guard let cur = CGEvent(source: nil)?.location else { return false }
        return abs(cur.x - r.lastRealLoc.x) < 2 && abs(cur.y - r.lastRealLoc.y) < 2
    }

    static func isInCorner(_ p: NSPoint, _ corner: HotCornerPosition, display: String) -> Bool {
        let named = NSScreen.screens.filter { $0.localizedName == display }
        let m: CGFloat = 3
        for sc in (named.isEmpty ? NSScreen.screens : named) {
            let f = sc.frame
            guard p.x >= f.minX - 1, p.x <= f.maxX + 1, p.y >= f.minY - 1, p.y <= f.maxY + 1 else { continue }
            let left = p.x <= f.minX + m, right = p.x >= f.maxX - m - 1
            let top = p.y >= f.maxY - m - 1, bottom = p.y <= f.minY + m
            switch corner {
            case .topLeft: if left && top { return true }
            case .topRight: if right && top { return true }
            case .bottomLeft: if left && bottom { return true }
            case .bottomRight: if right && bottom { return true }
            case .off: break
            }
        }
        return false
    }
}

// MARK: - 系统触发角（检测冲突，可一键替换）
enum SystemHotCorner {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension")!
    static func openSettings() { NSWorkspace.shared.open(settingsURL) }

    /// 当前系统该角的动作代码（0/1 = 无，10 = 关闭显示器，13 = 锁定屏幕 …）
    static func action(at corner: HotCornerPosition) -> Int? {
        guard let key = corner.dockKey else { return nil }
        return UserDefaults(suiteName: "com.apple.dock")?.object(forKey: key) as? Int
    }
    static func hasConflict(_ corner: HotCornerPosition) -> Bool {
        guard let a = action(at: corner) else { return false }
        return a > 1
    }
    static func actionName(_ a: Int) -> String {
        switch a {
        case 2: String(localized: "调度中心"); case 3: String(localized: "应用程序窗口"); case 4: String(localized: "桌面")
        case 5: String(localized: "启动屏幕保护程序"); case 6: String(localized: "停用屏幕保护程序"); case 7: String(localized: "程序坞")
        case 10: String(localized: "关闭显示器"); case 11: String(localized: "启动台")
        case 12: String(localized: "通知中心"); case 13: String(localized: "锁定屏幕"); case 14: String(localized: "快速备忘录")
        default: String(localized: "其他功能")
        }
    }
    /// 把系统该角改成「无操作」，交给 PanelRest
    static func clear(_ corner: HotCornerPosition) {
        guard let key = corner.dockKey else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        p.arguments = ["write", "com.apple.dock", key, "-int", "1"]
        try? p.run(); p.waitUntilExit()
        let k = Process()
        k.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        k.arguments = ["Dock"]
        try? k.run()
    }
}

// MARK: - 全局快捷键（Carbon，无需任何权限）
final class HotKeys {
    static let shared = HotKeys()
    private var refs: [EventHotKeyRef] = []
    private var installed = false
    /// 注册失败（被其他 App 占用）的快捷键序号
    private(set) var failed: Set<Int> = []

    func register() {
        unregister()
        if !installed {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                // 快捷键 2（默认 ⌘Esc）= 系统真正的「使显示器进入睡眠」（2026-12-02 用户要求）；黑屏中按它仍是唤醒
                let sleep = hk.id == 2 && !Blackout.shared.active
                DispatchQueue.main.async { sleep ? DisplaySleep.now() : Blackout.shared.toggle() }
                return noErr
            }, 1, &spec, nil, nil)
            installed = true
        }
        failed = []
        let s = Settings.shared
        for (i, k) in [s.shortcut1, s.shortcut2].enumerated() where k.isSet {
            // 两个快捷键设成同一个：第二个不必再注册，也不算「被其他 App 占用」
            if i == 1, s.shortcut1.isSet, k.keyCode == s.shortcut1.keyCode, k.modifiers == s.shortcut1.modifiers { continue }
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x53524553), id: UInt32(i + 1))
            if RegisterEventHotKey(UInt32(k.keyCode), UInt32(k.modifiers), id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                refs.append(ref)
            } else {
                failed.insert(i + 1)
            }
        }
    }
    func unregister() { refs.forEach { UnregisterEventHotKey($0) }; refs = [] }
    /// 至少有一个快捷键注册成功（可以用它唤醒）
    var hasWorkingShortcut: Bool { !refs.isEmpty }
}

// MARK: - 真正让显示器睡眠（和系统触发角「使显示器进入睡眠」相同）
// 显示器真正关闭，风扇 / 主控都休息；代价是期间截图全黑，程序模拟的操作也叫不醒它。
// 唤醒要不要密码由系统设置「锁定屏幕」决定，本 App 不改它。
enum DisplaySleep {
    static func now() {
        // 等按键松开再睡，否则松键本身会把显示器叫醒
        func waitRelease(_ tries: Int) {
            let held = CGEventSource.flagsState(.hidSystemState).intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
            if !held.isEmpty, tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { waitRelease(tries - 1) }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { request() }
            }
        }
        waitRelease(60)
    }
    private static func request() {
        // Apple 芯片上 IODisplayWrangler 的 IORequestIdle 返回成功但不起作用（2026-12-02 实测），只能用 pmset。
        // pmset 运行失败时退回黑屏。
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["displaysleepnow"]
        if (try? p.run()) != nil { return }
        Blackout.shared.toggle()
    }
}

// MARK: - 空闲自动黑屏（只按亲手操作计时，AI 在后台操作不会推迟它）
final class IdleWatcher {
    static let shared = IdleWatcher()
    private var timer: Timer?
    private var firedForThisIdle = false
    private var lastBlockedAt = Date.distantPast
    /// 播放视频最多能把自动黑屏推迟到「无人操作」多久（秒，默认 4 小时，长过任何一部电影）
    private static var maxPlayback: Double { UserDefaults.standard.object(forKey: "maxPlaybackSeconds") as? Double ?? 4 * 3600 }
    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
    }
    private func tick() {
        let s = Settings.shared
        guard s.idleAutoBlackout else { return }
        // 播放视频、演示等期间系统也不会关屏：同样当作「有人在看」，结束后重新计时
        // 但人已经几小时没碰过电脑（看着睡着了、循环播放）就不再等，免得整夜亮着（2026-12-22 加）
        if !Blackout.shared.active, RealInput.shared.secondsSinceActivity < Self.maxPlayback, Self.otherAppKeepsDisplayOn() { lastBlockedAt = Date() }
        // 「有人在用」宁可多算：物理设备信号、事件监听确认的输入任一条都算；
        // 两条监听都没看到而系统说有输入，也算；看不到键盘（没有输入监控权限）时直接看系统空闲时间。
        let r = RealInput.shared
        r.countUnseenSystemInput()
        var idle = min(r.secondsSinceActivity, Date().timeIntervalSince(lastBlockedAt))
        if !r.seesKeyboard { idle = min(idle, RealInput.hidIdle()) }
        if debugInput { print(String(format: "idle tick: idle=%.0fs activity=%.0fs system=%.0fs seesKeyboard=%d need=%ds", idle, r.secondsSinceActivity, RealInput.hidIdle(), r.seesKeyboard ? 1 : 0, s.idleMinutes * 60)) }
        if idle < Double(s.idleMinutes * 60) { firedForThisIdle = false; return }
        if !firedForThisIdle && !Blackout.shared.active {
            firedForThisIdle = true
            Blackout.shared.start()
        }
    }
}

// MARK: - 系统自带的「不活跃时关闭显示器」
// 它比 PanelRest 的定时更短时，显示器会先被系统真正关掉（截图、AI 操作会受影响）
enum SystemDisplaySleep {
    /// 当前电源下系统关闭显示器的分钟数；0 = 永不，nil = 读不到
    static var minutes: Int? {
        let key = "State:/IOKit/PowerManagement/CurrentSettings" as CFString
        guard let d = SCDynamicStoreCopyValue(nil, key) as? [String: Any] else { return nil }
        return (d["Display Sleep Timer"] as? NSNumber)?.intValue
    }
    /// 会抢在 PanelRest 前面关闭显示器时，返回系统的分钟数
    static func conflict(idleMinutes: Int) -> Int? {
        guard let m = minutes, m > 0, m <= idleMinutes else { return nil }
        return m
    }
    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension")!)
    }
    /// 弹窗提醒；用户可直接去系统设置调整
    static func alert(systemMinutes m: Int) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = String(localized: "系统会先关闭显示器")
        a.informativeText = String(localized: "系统「关闭显示器」的时间（\(m) 分钟）比这里短，显示器会先被系统关掉。")
        a.addButton(withTitle: String(localized: "打开系统设置"))
        a.addButton(withTitle: String(localized: "好"))
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { openSettings() }
    }
}

extension IdleWatcher {
    /// 「阻止显示器休眠」的两种类型名。Chrome / Electron / DaVinci Resolve 用的是旧名
    /// NoDisplaySleepAssertion（2026-11-18 实测 Chrome 播放视频时为 "Video Wake Lock"），只认新名会漏掉它们。
    private static let displayAssertionTypes: Set<String> = [
        kIOPMAssertionTypePreventUserIdleDisplaySleep as String, "NoDisplaySleepAssertion"
    ]
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    /// 系统私有函数：XPC 辅助进程（如 WebKit 的播放进程）属于哪个 App
    private static let responsiblePid: ResponsibleFn? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
            .map { unsafeBitCast($0, to: ResponsibleFn.self) }

    /// 有 App 正在播放视频、演示等，要求保持显示器亮着时返回 true（视频播放器、浏览器、Keynote、会议软件）。
    /// 2026-11-18 实测：Safari 播 YouTube 为 PreventUserIdleDisplaySleep「HTMLMediaElement playback」，Chrome 为 NoDisplaySleepAssertion「Video Wake Lock」，
    /// IINA、QuickTime 为 PreventUserIdleDisplaySleep。只播音乐时浏览器不会请求，照常按时黑屏。
    /// 只算「看得见的普通 App」：它是前台 App，或者它有窗口正显示在屏幕上（例如视频开在另一块屏幕）。
    /// 命令行工具（caffeinate、AI 代理脚本）和没有可见窗口的后台程序不算，否则 AI 干活时定时永远不会触发。
    static func otherAppKeepsDisplayOn() -> Bool {
        var out: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&out) == kIOReturnSuccess,
              let byPid = out?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        var holders: [pid_t] = []
        for (pid, list) in byPid {
            let p = pid.int32Value
            guard p != me else { continue }
            for a in list where ((a[kIOPMAssertionLevelKey as String] as? NSNumber)?.intValue ?? 0) > 0 {
                if displayAssertionTypes.contains(a[kIOPMAssertionTypeKey as String] as? String ?? "") { holders.append(p) }
            }
        }
        guard !holders.isEmpty else { return false }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var visible: Set<pid_t>?   // 有屏幕上普通窗口的进程，用到时才读
        for p in holders {
            guard let app = owningApp(of: p), app.processIdentifier != me else { continue }
            if app.processIdentifier == front { return true }
            if visible == nil { visible = onScreenWindowOwners() }
            if visible!.contains(app.processIdentifier) { return true }
        }
        return false
    }

    /// 持有请求的进程所属的普通 App。App 本身持有（Chrome、IINA、QuickTime）直接返回；
    /// App 内部的辅助进程（.app / .xpc 里的程序）找它负责的 App；/usr/bin/caffeinate 这类命令行工具返回 nil。
    private static func owningApp(of pid: pid_t) -> NSRunningApplication? {
        if let app = NSRunningApplication(processIdentifier: pid) {
            return app.activationPolicy == .regular ? app : nil
        }
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let path = String(cString: buf)
        guard path.contains(".app/") || path.contains(".xpc/"),
              let r = responsiblePid?(pid), r > 0, r != pid,
              let app = NSRunningApplication(processIdentifier: r), app.activationPolicy == .regular else { return nil }
        return app
    }

    /// 在屏幕上显示着普通窗口（第 0 层、不透明度 > 0）的进程
    private static func onScreenWindowOwners() -> Set<pid_t> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var s = Set<pid_t>()
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0
            && ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0 {
            if let p = w[kCGWindowOwnerPID as String] as? Int { s.insert(pid_t(p)) }
        }
        return s
    }
}

// MARK: - 开机自启
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }
    /// 按设置登记或取消；每次启动都会调用，保证重装、更新后仍然有效
    static func apply() {
        do {
            if Settings.shared.launchAtLogin {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("PanelRest login item: \(error.localizedDescription)")
        }
    }
    static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

