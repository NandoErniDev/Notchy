import Foundation
import Combine
import CoreAudio
import IOKit
import AppKit

// MARK: - CoreAudio-Helfer

private func propAddr(_ sel: AudioObjectPropertySelector,
                      _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                      _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
}

private func getValue<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                         _ fallback: T) -> T? {
    var a = propAddr(sel, scope, element)
    var size = UInt32(MemoryLayout<T>.size)
    var value = fallback
    let err = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0)
    }
    return err == noErr ? value : nil
}

@discardableResult
private func setValue<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope,
                         _ element: AudioObjectPropertyElement,
                         _ value: T) -> Bool {
    var a = propAddr(sel, scope, element)
    var v = value
    let err = withUnsafeMutablePointer(to: &v) {
        AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0)
    }
    return err == noErr
}

private func isSettable(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope,
                        _ element: AudioObjectPropertyElement) -> Bool {
    var a = propAddr(sel, scope, element)
    var s: DarwinBoolean = false
    guard AudioObjectIsPropertySettable(obj, &a, &s) == noErr else { return false }
    return s.boolValue
}

private func deviceName(_ id: AudioObjectID) -> String {
    var a = propAddr(kAudioObjectPropertyName)
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var name: Unmanaged<CFString>?
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &name) == noErr,
          let s = name?.takeUnretainedValue() else { return "Gerät" }
    return s as String
}

/// Anzahl Ausgangskanäle – 0 heißt: reines Eingabegerät
private func outputChannels(_ id: AudioObjectID) -> Int {
    var a = propAddr(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

// MARK: - Ausgabe & Lautstärke

struct AudioOutput: Identifiable, Equatable {
    var id: AudioDeviceID
    var name: String
    var transport: UInt32

    var symbol: String {
        switch transport {
        case UInt32(kAudioDeviceTransportTypeBluetooth), UInt32(kAudioDeviceTransportTypeBluetoothLE): return "dot.radiowaves.left.and.right"
        case UInt32(kAudioDeviceTransportTypeUSB): return "cable.connector"
        case UInt32(kAudioDeviceTransportTypeBuiltIn): return "laptopcomputer"
        case UInt32(kAudioDeviceTransportTypeHDMI), UInt32(kAudioDeviceTransportTypeDisplayPort): return "display"
        case UInt32(kAudioDeviceTransportTypeAirPlay): return "airplayaudio"
        default: return "hifispeaker"
        }
    }
}

/// Ausgabegeräte, Lautstärke und Stummschaltung über CoreAudio. Änderungen von
/// außen (Tasten, Kontrollzentrum) kommen über Property-Listener an, nicht per Polling.
final class AudioManager: ObservableObject {
    @Published var outputs: [AudioOutput] = []
    @Published var currentID: AudioDeviceID = 0
    @Published var volume: Double = 0
    @Published var muted = false
    @Published var supportsVolume = false

    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var listener: AudioObjectPropertyListenerBlock?

    var current: AudioOutput? { outputs.first { $0.id == currentID } }
    var currentName: String { current?.name ?? "Keine Ausgabe" }

    init() {
        rebuild()
        listen()
    }

    deinit {
        if let listener {
            var a = propAddr(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(system, &a, DispatchQueue.main, listener)
        }
    }

    private func listen() {
        var a = propAddr(kAudioHardwarePropertyDefaultOutputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebuild()
        }
        listener = block
        AudioObjectAddPropertyListenerBlock(system, &a, DispatchQueue.main, block)
    }

    func rebuild() {
        var devices: [AudioOutput] = []
        var a = propAddr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return }
        for id in ids where outputChannels(id) > 0 {
            let transport = getValue(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain, UInt32(0)) ?? 0
            devices.append(AudioOutput(id: id, name: deviceName(id), transport: transport))
        }
        devices.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if devices != outputs { outputs = devices }

        let def = getValue(system, kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal,
                           kAudioObjectPropertyElementMain, AudioDeviceID(0)) ?? 0
        if def != currentID { currentID = def }
        readVolume()
    }

    private func readVolume() {
        guard currentID != 0 else { return }
        var value: Double = 0
        var settable = false
        if let v = getValue(currentID, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput,
                            kAudioObjectPropertyElementMain, Float(0)) {
            value = Double(v)
            settable = isSettable(currentID, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput,
                                  kAudioObjectPropertyElementMain)
        } else if let v = getValue(currentID, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput,
                                   1, Float(0)) {
            value = Double(v)
            settable = isSettable(currentID, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, 1)
        }
        let m = getValue(currentID, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput,
                         kAudioObjectPropertyElementMain, UInt32(0)) ?? 0
        if abs(value - volume) > 0.005 { volume = value }
        if (m != 0) != muted { muted = m != 0 }
        if settable != supportsVolume { supportsVolume = settable }
    }

    func select(_ device: AudioOutput) {
        var id = device.id
        var a = propAddr(kAudioHardwarePropertyDefaultOutputDevice)
        if AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr {
            currentID = device.id
            readVolume()
        }
    }

    func setVolume(_ v: Double) {
        guard currentID != 0, supportsVolume else { return }
        let clamped = Float(min(1, max(0, v)))
        var ok = setValue(currentID, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput,
                          kAudioObjectPropertyElementMain, clamped)
        if !ok {
            ok = setValue(currentID, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, 1, clamped)
            _ = setValue(currentID, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, 2, clamped)
        }
        if ok {
            volume = Double(clamped)
            if muted { setMuted(false) }
        }
    }

    func toggleMute() { setMuted(!muted) }

    func setMuted(_ m: Bool) {
        guard currentID != 0 else { return }
        if setValue(currentID, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput,
                    kAudioObjectPropertyElementMain, UInt32(m ? 1 : 0)) {
            muted = m
        }
    }

    func refresh() { rebuild() }
}

// MARK: - Display-Helligkeit

/// Helligkeit des eingebauten Displays. DisplayServices ist eine private, aber
/// stabile Systemschnittstelle; sie wird bewusst isoliert geladen und bei Fehlen
/// schaltet die Oberfläche auf „nicht verfügbar" statt einen toten Regler zu zeigen.
final class DisplayManager: ObservableObject {
    @Published var brightness: Double = 0.5
    @Published var available = false
    @Published var external = false

    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private var getFn: GetFn?
    private var setFn: SetFn?
    private var display: CGDirectDisplayID = 0

    init() {
        let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
        if let h, let g = dlsym(h, "DisplayServicesGetBrightness"), let s = dlsym(h, "DisplayServicesSetBrightness") {
            getFn = unsafeBitCast(g, to: GetFn.self)
            setFn = unsafeBitCast(s, to: SetFn.self)
        }
        pick()
        refresh()
    }

    /// Immer das eingebaute Display regeln – bei geschlossenem Deckel ist der
    /// Hauptbildschirm der externe Monitor, dessen Helligkeit macOS nicht anbietet.
    private func pick() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var n: UInt32 = 0
        if CGGetActiveDisplayList(8, &ids, &n) == .success {
            for i in 0..<Int(n) where CGDisplayIsBuiltin(ids[i]) != 0 {
                display = ids[i]
                return
            }
        }
        display = CGMainDisplayID()
    }

    func refresh() {
        pick()
        let isExternal = CGDisplayIsBuiltin(display) == 0
        if isExternal != external { external = isExternal }
        guard let getFn, !isExternal else {
            if available { available = false }
            return
        }
        var v: Float = 0
        let ok = getFn(display, &v) == 0
        if ok != available { available = ok }
        if ok, abs(Double(v) - brightness) > 0.01 { brightness = Double(v) }
    }

    func set(_ v: Double) {
        guard let setFn, !external else { return }
        let clamped = Float(min(1, max(0, v)))
        if setFn(display, clamped) == 0 {
            brightness = Double(clamped)
        } else {
            available = false
        }
    }
}

// MARK: - Tastaturbeleuchtung

/// Tastaturbeleuchtung über die HID-Eigenschaft des Apple-HID-Treibers.
/// Auf Geräten ohne Beleuchtung (oder ohne Schreibrecht) bleibt der Regler
/// sichtbar als „nicht verfügbar" – es wird nichts vorgetäuscht.
final class KeyboardBacklightManager: ObservableObject {
    @Published var level: Double = 0
    @Published var available = false
    @Published var reason = "Nicht verfügbar"

    private var service: io_service_t = 0

    init() {
        open()
        read()
    }

    deinit {
        if service != 0 { IOObjectRelease(service) }
    }

    private func open() {
        guard service == 0 else { return }
        for name in ["AppleHIDKeyboardEventDriverV2", "AppleUSBTCKeyboard", "IOHIDDevice"] {
            let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
            if s != 0 {
                service = s
                return
            }
        }
    }

    private var property: CFString { "KeyboardBacklightBrightness" as CFString }

    func read() {
        guard service != 0 else {
            available = false
            reason = "Keine Tastaturbeleuchtung"
            return
        }
        guard let raw = IORegistryEntryCreateCFProperty(service, property, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            available = false
            reason = "Keine Tastaturbeleuchtung"
            return
        }
        let v = (raw as? NSNumber)?.doubleValue ?? 0
        available = true
        reason = ""
        if abs(v - level) > 0.01 { level = v }
    }

    func set(_ v: Double) {
        guard available, service != 0 else { return }
        let clamped = min(1, max(0, v))
        let ok = IORegistryEntrySetCFProperty(service, property, NSNumber(value: clamped)) == KERN_SUCCESS
        if ok {
            level = clamped
        } else {
            // Ohne Schreibrecht bleibt nur die ehrliche Meldung
            available = false
            reason = "Kein Zugriff"
        }
    }
}
