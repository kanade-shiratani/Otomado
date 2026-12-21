// Otomado — アプリごとの音量ミキサー（メニューバー常駐 / macOS 14.2 以降）
//
// 仕組み: 音量を変えたアプリの音だけを Core Audio の Process Tap で受け取り、
//         元の音を止め、音量を掛けた音を出力デバイスへ流し直す。
//         100% のアプリには手を加えない（パネル表示中のメーター計測を除く）。

import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import ServiceManagement
import SwiftUI

// MARK: - Core Audio ヘルパー

let systemObject = AudioObjectID(kAudioObjectSystemObject)

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func readValue<T>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
    var addr = addr
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    guard AudioObjectHasProperty(object, &addr) else { return nil }
    let err = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
    return err == noErr ? value : nil
}

@discardableResult
func writeValue<T>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ newValue: T) -> Bool {
    var addr = addr
    var value = newValue
    return AudioObjectSetPropertyData(object, &addr, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
}

func isSettable(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
    var addr = addr
    var settable: DarwinBoolean = false
    guard AudioObjectHasProperty(object, &addr),
          AudioObjectIsPropertySettable(object, &addr, &settable) == noErr else { return false }
    return settable.boolValue
}

func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return nil }
    return value?.takeRetainedValue() as String?
}

func audioProcessObjects() -> [AudioObjectID] {
    var addr = address(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(systemObject, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

func listen(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ handler: @escaping () -> Void) {
    var addr = addr
    guard AudioObjectHasProperty(object, &addr) else { return }
    AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main) { _, _ in handler() }
}

struct AudioError: Error {
    let step: String
    let code: OSStatus
}

func check(_ err: OSStatus, _ step: String) throws {
    if err != noErr { throw AudioError(step: step, code: err) }
}

// MARK: - 権限（システムオーディオの録音）

// 許可状態を調べる公開 API がないため、システムの関数を実行時に探して使う。
// 見つからない場合は許可済みとみなす（macOS 側が必要に応じて確認を出す）。
enum AudioPermission {
    enum Status { case granted, denied, unknown }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private static let preflight: Preflight? = {
        guard let h = handle, let p = dlsym(h, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(p, to: Preflight.self)
    }()
    private static let requestFn: Request? = {
        guard let h = handle, let p = dlsym(h, "TCCAccessRequest") else { return nil }
        return unsafeBitCast(p, to: Request.self)
    }()

    static var status: Status {
        guard let preflight else { return .granted }
        switch preflight(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }

    static func request(_ done: @escaping () -> Void) {
        guard let requestFn else { return done() }
        requestFn(service, nil) { _ in DispatchQueue.main.async(execute: done) }
    }
}

// MARK: - 音声処理

/// UI と音声スレッドで共有する値。[0] = 目標ゲイン, [1] = ピーク
final class SharedLevels {
    let p: UnsafeMutablePointer<Float>
    init() {
        p = .allocate(capacity: 2)
        p.initialize(repeating: 0, count: 2)
    }
    deinit { p.deallocate() }

    func setGain(_ g: Float) { p[0] = g }
    func takePeak() -> Float {
        let v = p[1]
        p[1] = 0
        return v
    }
}

struct TapPlan: Equatable {
    var processes: [AudioObjectID]
    var controls: Bool          // true: 音量を変える / false: メーター計測のみ
    var outputUID: String
    var generation: Int         // 増えると作り直す
}

struct TapRequest: Equatable {
    var plan: TapPlan
    var active: Bool
}

final class TapSession {
    let plan: TapPlan
    private let levels: SharedLevels
    private let current: UnsafeMutablePointer<Float>
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var running = false

    init(plan: TapPlan, levels: SharedLevels) throws {
        self.plan = plan
        self.levels = levels
        current = .allocate(capacity: 1)
        current.initialize(to: 0)
        do { try build() } catch {
            destroy()
            throw error
        }
    }

    deinit {
        destroy()
        current.deallocate()
    }

    private func build() throws {
        let desc = CATapDescription(stereoMixdownOfProcesses: plan.processes)
        desc.uuid = UUID()
        desc.name = "Otomado"
        desc.isPrivate = true
        desc.muteBehavior = plan.controls ? .muted : .unmuted
        try check(AudioHardwareCreateProcessTap(desc, &tapID), "タップの作成")

        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Otomado",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: plan.outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: plan.outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &deviceID), "出力の準備")

        let shared = levels.p
        let cur = current
        let audible = plan.controls
        let err = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil) { _, input, _, output, _ in
            renderAudio(input: input, output: output, shared: shared, current: cur, audible: audible)
        }
        try check(err, "音声処理の登録")
    }

    func setRunning(_ on: Bool) throws {
        guard on != running, let procID else { return }
        if on {
            current.pointee = 0     // 無音から滑らかに立ち上げる
            try check(AudioDeviceStart(deviceID, procID), "音声処理の開始")
        } else {
            AudioDeviceStop(deviceID, procID)
        }
        running = on
    }

    func destroy() {
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
            self.procID = nil
        }
        if deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
            deviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        running = false
    }
}

/// 音声スレッドで呼ばれる。メモリ確保やロックをしないこと。
func renderAudio(input: UnsafePointer<AudioBufferList>,
                 output: UnsafeMutablePointer<AudioBufferList>,
                 shared: UnsafeMutablePointer<Float>,
                 current: UnsafeMutablePointer<Float>,
                 audible: Bool) {
    let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    let outs = UnsafeMutableAudioBufferListPointer(output)
    for i in 0..<outs.count {
        if let d = outs[i].mData { memset(d, 0, Int(outs[i].mDataByteSize)) }
    }
    // 出力機器がマイクを兼ねる場合、その入力が先に並ぶ。タップは最後。
    guard ins.count > 0 else { return }
    let inBuf = ins[ins.count - 1]
    let inCh = Int(inBuf.mNumberChannels)
    guard inCh > 0, let inRaw = inBuf.mData else { return }
    let src = inRaw.assumingMemoryBound(to: Float.self)
    var frames = Int(inBuf.mDataByteSize) / (MemoryLayout<Float>.size * inCh)

    var left: UnsafeMutablePointer<Float>?
    var right: UnsafeMutablePointer<Float>?
    var leftStride = 1
    var rightStride = 1
    if audible, outs.count > 0, outs[0].mNumberChannels > 0, let d = outs[0].mData {
        let base = d.assumingMemoryBound(to: Float.self)
        let ch = Int(outs[0].mNumberChannels)
        frames = min(frames, Int(outs[0].mDataByteSize) / (MemoryLayout<Float>.size * ch))
        left = base
        leftStride = ch
        if ch >= 2 {
            right = base + 1
            rightStride = ch
        } else if outs.count > 1, outs[1].mNumberChannels > 0, let d2 = outs[1].mData {
            let ch2 = Int(outs[1].mNumberChannels)
            right = d2.assumingMemoryBound(to: Float.self)
            rightStride = ch2
            frames = min(frames, Int(outs[1].mDataByteSize) / (MemoryLayout<Float>.size * ch2))
        }
    }
    guard frames > 0 else { return }

    let target = shared[0]
    var gain = current.pointee
    let step = (target - gain) / Float(frames)
    var peak = shared[1]
    for f in 0..<frames {
        gain += step
        let l = src[f * inCh] * gain
        let r = (inCh > 1 ? src[f * inCh + 1] : src[f * inCh]) * gain
        peak = max(peak, max(abs(l), abs(r)))
        if let left {
            if let right {
                left[f * leftStride] = l
                right[f * rightStride] = r
            } else {
                left[f * leftStride] = (l + r) * 0.5
            }
        }
    }
    current.pointee = target
    shared[1] = peak
}

/// タップの作成・破棄は時間がかかることがあるため専用キューで行う。
final class AudioEngine {
    private let queue = DispatchQueue(label: "otomado.engine", qos: .userInitiated)
    private var sessions: [String: TapSession] = [:]
    var onError: ((String?) -> Void)?

    func apply(_ requests: [String: TapRequest], levels: [String: SharedLevels]) {
        queue.async { [self] in
            var message: String?
            for key in Array(sessions.keys) where requests[key] == nil {
                sessions.removeValue(forKey: key)?.destroy()
            }
            for (key, request) in requests {
                guard let shared = levels[key] else { continue }
                do {
                    if sessions[key]?.plan != request.plan {
                        // 切り替え中に元の音量で鳴らないよう、新しい方を作ってから古い方を消す
                        let new = try TapSession(plan: request.plan, levels: shared)
                        sessions[key]?.destroy()
                        sessions[key] = new
                    }
                    try sessions[key]?.setRunning(request.active)
                } catch {
                    // 失敗したら必ず解除し、アプリ本来の音に戻す
                    sessions.removeValue(forKey: key)?.destroy()
                    if let e = error as? AudioError {
                        message = "\(e.step)に失敗しました（コード \(e.code)）"
                    }
                }
            }
            DispatchQueue.main.async { self.onError?(message) }
        }
    }

    func shutdown() {
        queue.sync {
            sessions.values.forEach { $0.destroy() }
            sessions.removeAll()
        }
    }
}

// MARK: - 音を出しているプロセスとアプリの対応付け

struct AppIdentity {
    let key: String
    let name: String
    let icon: NSImage
}

enum ProcessResolver {
    // Safari のように別プロセスが音を出すアプリの「親」を調べる（なければ使わない）
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsible: ResponsibleFn? = {
        guard let h = dlopen(nil, RTLD_NOW),
              let p = dlsym(h, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(p, to: ResponsibleFn.self)
    }()

    private static func path(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
    }

    private static func bundle(inPath path: String) -> AppIdentity? {
        guard let r = path.range(of: ".app/") else { return nil }
        let appPath = String(path[..<r.lowerBound]) + ".app"
        let id = Bundle(path: appPath)?.bundleIdentifier ?? appPath
        var name = FileManager.default.displayName(atPath: appPath)
        if name.hasSuffix(".app") { name.removeLast(4) }
        return AppIdentity(key: id, name: name, icon: NSWorkspace.shared.icon(forFile: appPath))
    }

    static func identify(_ pid: pid_t) -> AppIdentity? {
        guard let own = path(pid) else { return nil }
        if let app = bundle(inPath: own) { return app }
        if let parent = responsible?(pid), parent > 0, parent != pid,
           let p = path(parent), let app = bundle(inPath: p) { return app }

        let exe = (own as NSString).lastPathComponent
        let isSystemSound = exe == "systemsoundserverd"
        let symbol = isSystemSound ? "bell.fill" : "gearshape.fill"
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()
        return AppIdentity(key: "process:" + exe, name: isSystemSound ? "システム音" : exe, icon: icon)
    }
}

// MARK: - 状態

struct AppItem: Identifiable {
    let id: String
    let name: String
    let icon: NSImage
    var volume: Float
    var muted: Bool
}

final class MeterModel: ObservableObject {
    @Published var levels: [String: Float] = [:]
    @Published var master: Float = 0
}

final class MixerModel: ObservableObject {
    @Published var apps: [AppItem] = []
    @Published var permission = AudioPermission.status
    @Published var errorText: String?
    @Published var deviceName = "—"
    @Published var masterVolume: Float = 1
    @Published var masterMuted = false
    @Published var masterAdjustable = false
    @Published var masterMutable = false
    let meters = MeterModel()

    private struct Tracked {
        let pid: pid_t
        let identity: AppIdentity
    }
    private struct Saved: Codable {
        var volume: Float
        var muted: Bool
    }

    private let engine = AudioEngine()
    private var tracked: [AudioObjectID: Tracked] = [:]
    private var levels: [String: SharedLevels] = [:]
    private var processes: [String: [AudioObjectID]] = [:]
    private var lastPlayed: [String: Date] = [:]
    private var controlled: Set<String> = []
    private var lastRequests: [String: TapRequest] = [:]
    private var saved: [String: Saved] = [:]
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var deviceUID: String?
    private var listenedDevices: Set<AudioObjectID> = []
    private var generation = 0
    private var panelVisible = false
    private var refreshTimer: Timer?
    private var meterTimer: Timer?

    private static let savedKey = "volumes"
    private let volumeAddr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    private let muteAddr = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)

    func start() {
        if let data = UserDefaults.standard.data(forKey: Self.savedKey),
           let decoded = try? JSONDecoder().decode([String: Saved].self, from: data) {
            saved = decoded
        }
        engine.onError = { [weak self] text in
            guard let self, self.errorText != text else { return }
            self.errorText = text
        }
        listen(systemObject, address(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] in
            self?.updateDevice()
            self?.refresh()
        }
        listen(systemObject, address(kAudioHardwarePropertyProcessObjectList)) { [weak self] in self?.refresh() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.rebuild() }

        updateDevice()
        refresh()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 0.3
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t

        if permission == .unknown {
            AudioPermission.request { [weak self] in self?.refresh() }
        }
    }

    func stop() { engine.shutdown() }

    // MARK: 出力デバイス

    private func updateDevice() {
        guard let id = readValue(systemObject, address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)),
              id != kAudioObjectUnknown else {
            deviceUID = nil
            deviceName = "出力なし"
            masterAdjustable = false
            masterMutable = false
            return
        }
        device = id
        deviceUID = readString(id, kAudioDevicePropertyDeviceUID)
        deviceName = readString(id, kAudioObjectPropertyName) ?? "スピーカー"
        if listenedDevices.insert(id).inserted {
            listen(id, volumeAddr) { [weak self] in self?.readMaster() }
            listen(id, muteAddr) { [weak self] in self?.readMaster() }
            listen(id, address(kAudioDevicePropertyNominalSampleRate)) { [weak self] in
                if self?.device == id { self?.rebuild() }
            }
        }
        readMaster()
    }

    private func readMaster() {
        masterAdjustable = isSettable(device, volumeAddr)
        masterMutable = isSettable(device, muteAddr)
        masterVolume = readValue(device, volumeAddr, Float32(1)) ?? 1
        masterMuted = (readValue(device, muteAddr, UInt32(0)) ?? 0) != 0
    }

    func setMaster(_ v: Float) {
        guard masterAdjustable else { return }
        if masterMuted { toggleMasterMute() }
        masterVolume = v
        writeValue(device, volumeAddr, Float32(v))
    }

    func toggleMasterMute() {
        guard masterMutable else { return }
        masterMuted.toggle()
        writeValue(device, muteAddr, UInt32(masterMuted ? 1 : 0))
    }

    private func rebuild() {
        // 連続した変更が落ち着いてから作り直す
        generation += 1
        let g = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.generation == g else { return }
            self.updateDevice()
            self.refresh()
        }
    }

    // MARK: アプリ一覧

    func refresh() {
        let status = AudioPermission.status
        if status != permission { permission = status }

        let live = audioProcessObjects()
        let liveSet = Set(live)
        tracked = tracked.filter { liveSet.contains($0.key) }
        let myPID = getpid()
        var groups: [String: [AudioObjectID]] = [:]
        var identities: [String: AppIdentity] = [:]
        let now = Date()

        for object in live {
            if tracked[object] == nil {
                guard let pid = readValue(object, address(kAudioProcessPropertyPID), pid_t(0)),
                      pid > 0, pid != myPID, let identity = ProcessResolver.identify(pid) else { continue }
                tracked[object] = Tracked(pid: pid, identity: identity)
                listen(object, address(kAudioProcessPropertyIsRunningOutput)) { [weak self] in self?.refresh() }
            }
            guard let entry = tracked[object] else { continue }
            let key = entry.identity.key
            groups[key, default: []].append(object)
            identities[key] = entry.identity
            if (readValue(object, address(kAudioProcessPropertyIsRunningOutput), UInt32(0)) ?? 0) != 0 {
                lastPlayed[key] = now
            }
        }
        processes = groups.mapValues { $0.sorted() }
        lastPlayed = lastPlayed.filter { groups[$0.key] != nil }
        controlled = controlled.filter { groups[$0] != nil }

        // 起動後に一度でも音を出したアプリと、音量を変えてあるアプリを表示する
        let visible = groups.keys.filter { lastPlayed[$0] != nil || saved[$0] != nil }
        let oldIDs = apps.map(\.id)
        if Set(visible) != Set(oldIDs) {
            apps = visible.compactMap { key -> AppItem? in
                guard let who = identities[key] else { return nil }
                let s = saved[key]
                return AppItem(id: key, name: who.name, icon: who.icon,
                               volume: s?.volume ?? 1, muted: s?.muted ?? false)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            for app in apps { pushGain(app) }
            levels = levels.filter { groups[$0.key] != nil }
        }
        syncEngine()
    }

    private func pushGain(_ app: AppItem) {
        let shared = levels[app.id] ?? SharedLevels()
        levels[app.id] = shared
        // 二乗カーブ: つまみの位置と聞こえ方の差を小さくする
        shared.setGain(app.muted ? 0 : app.volume * app.volume)
    }

    private func syncEngine(force: Bool = false) {
        var requests: [String: TapRequest] = [:]
        if permission == .granted, let uid = deviceUID {
            let now = Date()
            for app in apps {
                guard let ids = processes[app.id], !ids.isEmpty else { continue }
                if app.volume < 0.999 || app.muted {
                    controlled.insert(app.id)
                } else if !panelVisible {
                    controlled.remove(app.id)
                }
                let controls = controlled.contains(app.id)
                let active = lastPlayed[app.id].map { now.timeIntervalSince($0) < 3 } ?? false
                guard controls || (panelVisible && active) else { continue }
                requests[app.id] = TapRequest(
                    plan: TapPlan(processes: ids, controls: controls, outputUID: uid, generation: generation),
                    active: active)
            }
        }
        guard force || requests != lastRequests else { return }
        lastRequests = requests
        engine.apply(requests, levels: levels)
    }

    // MARK: 操作

    func setVolume(_ key: String, _ v: Float) {
        update(key) { app in
            app.volume = v
            app.muted = false
        }
    }

    func toggleMute(_ key: String) {
        update(key) { $0.muted.toggle() }
    }

    func resetAll() {
        saved.removeAll()
        for i in apps.indices {
            apps[i].volume = 1
            apps[i].muted = false
            pushGain(apps[i])
        }
        persist()
        syncEngine()
    }

    private func update(_ key: String, _ change: (inout AppItem) -> Void) {
        guard let i = apps.firstIndex(where: { $0.id == key }) else { return }
        change(&apps[i])
        let app = apps[i]
        pushGain(app)
        saved[key] = (app.volume >= 0.999 && !app.muted) ? nil : Saved(volume: app.volume, muted: app.muted)
        persist()
        syncEngine()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.savedKey)
        }
    }

    // MARK: パネル

    func panelOpened() {
        panelVisible = true
        updateDevice()
        refresh()
        syncEngine(force: true)     // 前回失敗したものも再試行
        meterTimer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in self?.updateMeters() }
        RunLoop.main.add(t, forMode: .common)
        meterTimer = t
    }

    func panelClosed() {
        panelVisible = false
        meterTimer?.invalidate()
        meterTimer = nil
        meters.levels = [:]
        meters.master = 0
        syncEngine()
    }

    private func updateMeters() {
        var next: [String: Float] = [:]
        var top: Float = 0
        for (key, shared) in levels {
            let peak = min(1, shared.takePeak())
            let db = 20 * log10(max(peak, 0.00001))
            let height = max(0, min(1, (db + 50) / 50))     // -50dB〜0dB
            let value = max(height, (meters.levels[key] ?? 0) - 0.06)
            next[key] = value
            top = max(top, value)
        }
        meters.levels = next
        meters.master = masterMuted ? 0 : top * masterVolume
    }
}

// MARK: - 画面

struct Fader: View {
    let label: String
    let value: Float
    let level: Float
    let dimmed: Bool
    let onChange: (Float) -> Void

    private let knob: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let travel = geo.size.height - knob
            let y = CGFloat(1 - value) * travel
            ZStack(alignment: .top) {
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.12))
                    RoundedRectangle(cornerRadius: 3)
                        .fill(dimmed ? Color.gray : Color.green)
                        .frame(height: max(0, geo.size.height * CGFloat(level)))
                }
                .frame(width: 8)
                RoundedRectangle(cornerRadius: 3)
                    .fill(dimmed ? Color.gray : Color.accentColor)
                    .frame(width: 28, height: knob)
                    .shadow(radius: 1, y: 1)
                    .offset(y: y)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let v = 1 - (g.location.y - knob / 2) / travel
                onChange(Float((min(1, max(0, v)) * 100).rounded() / 100))
            })
        }
        .frame(width: 44, height: 150)
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(value) }, set: { onChange(Float($0)) }), in: 0...1) { Text(label) }
        }
    }
}

struct Channel: View {
    let id: String?             // nil = 出力デバイス
    let name: String
    let icon: NSImage?
    let volume: Float
    let muted: Bool
    let adjustable: Bool
    let mutable: Bool
    @ObservedObject var meters: MeterModel
    let onVolume: (Float) -> Void
    let onMute: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Group {
                if let icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "hifispeaker.fill").resizable().scaledToFit().padding(3)
                }
            }
            .frame(width: 32, height: 32)

            Text(name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 30, alignment: .top)
                .help(name)

            Fader(label: name, value: volume,
                  level: id.map { meters.levels[$0] ?? 0 } ?? meters.master,
                  dimmed: muted || !adjustable, onChange: onVolume)
                .disabled(!adjustable)

            Text("\(Int((volume * 100).rounded()))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(muted ? .secondary : .primary)

            Button(action: onMute) {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(muted ? Color.red : Color.primary)
                    .frame(width: 28, height: 20)
            }
            .buttonStyle(.borderless)
            .disabled(!mutable)
            .help(muted ? "ミュートを解除" : "ミュート")
            .accessibilityLabel(muted ? "\(name)のミュートを解除" : "\(name)をミュート")
        }
        .frame(width: 80)
    }
}

struct MixerView: View {
    @ObservedObject var model: MixerModel
    @State private var loginItem = SMAppService.mainApp.status == .enabled

    private var ready: Bool { model.permission == .granted }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("音量ミキサー").font(.headline)
                Spacer()
                Menu {
                    Button("すべて100%に戻す") { model.resetAll() }
                    Toggle("ログイン時に起動", isOn: Binding(get: { loginItem }, set: setLoginItem))
                    Divider()
                    Button("Otomadoを終了") { NSApp.terminate(nil) }
                } label: {
                    Image(systemName: "gearshape")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("設定")
            }

            if !ready { permissionBanner }
            if let text = model.errorText {
                Text(text).font(.caption).foregroundStyle(.red)
            }

            HStack(alignment: .top, spacing: 8) {
                Channel(id: nil, name: model.deviceName, icon: nil,
                        volume: model.masterVolume, muted: model.masterMuted,
                        adjustable: model.masterAdjustable, mutable: model.masterMutable,
                        meters: model.meters,
                        onVolume: model.setMaster, onMute: model.toggleMasterMute)
                Divider()
                if model.apps.isEmpty {
                    Text("音を出しているアプリが\nここに表示されます")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(width: 200, height: 260)
                } else {
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 4) {
                            ForEach(model.apps) { app in
                                Channel(id: app.id, name: app.name, icon: app.icon,
                                        volume: app.volume, muted: app.muted,
                                        adjustable: ready, mutable: ready,
                                        meters: model.meters,
                                        onVolume: { model.setVolume(app.id, $0) },
                                        onMute: { model.toggleMute(app.id) })
                            }
                        }
                        .padding(.bottom, 10)
                    }
                    .frame(width: CGFloat(min(max(model.apps.count, 2), 7)) * 84)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("アプリの音量を変えるには「システムオーディオの録音」の許可が必要です。音声は保存も送信もしません。")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Button("システム設定を開く") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        .frame(maxWidth: 290, alignment: .leading)
    }

    private func setLoginItem(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            model.errorText = "ログイン項目を変更できませんでした"
        }
        loginItem = SMAppService.mainApp.status == .enabled
    }
}

// MARK: - 起動

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = MixerModel()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "音量ミキサー")
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        statusItem = item

        let host = NSHostingController(rootView: MixerView(model: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.delegate = self
        model.start()
    }

    @objc private func togglePanel() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem?.button {
            model.panelOpened()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func popoverDidClose(_ notification: Notification) { model.panelClosed() }
    func applicationWillTerminate(_ notification: Notification) { model.stop() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
