import Accelerate
// Macap: capture device (UVC capture card / camera) -> Apple low-latency
// frame interpolation (X2) -> fixed-cadence presentation. Away from home: the PS Remote Play window instead of a device.
//
// Usage (inside the .app bundle):
//   Macap --list
//   Macap [--device <name substring>] [--screen <index>] [--offset <ms>]
//                 [--no-interp] [--audio <name substring>] [--log <path>] [--seconds <n>]
import AppKit
import AVFoundation
import CryptoKit
import CoreMedia
import CoreVideo
import VideoToolbox
import CoreImage
import Darwin.Mach
import IOSurface
import Metal
import MetalFX
import ScreenCaptureKit

// MARK: - Arguments

struct Options {
    var list = false
    var device = ""
    var deviceExplicit = false
    var screen = 0
    var screenExplicit = false   // --screen <index> was given
    var screenNameExplicit = false
    var offsetMs = 0.0       // capture PTS -> interpolated frame on screen; 0 = adaptive
    var followArrival = true // hold = this frame's own delivery delay + processing time (false: fixed hold sized for the slowest recent delivery)
    var leadMs = -1.0        // hand a frame to the display layer this long before the refresh it is meant for; <0 = automatic
    var votePick = false     // second version of the choice (switch halves by vote)
    var exactRepeat = false  // repeats must be bit-identical (the rule before cards with noisy repeats)
    var legacyPick = false   // old per-frame choice of which 60 fps capture frames carry a new 30 fps picture
    var holdBandMs = -1.0    // slack beyond one refresh that is tolerated before the hold comes down; <0 = automatic (12 was the old steady value)
    var steady = true        // once the hold had to go up a step it stays there: every step change cost ~6 misplaced frames on the glass (--stepping: lower average delay, a blip every ~8 s)
    var marginMs = -1.0      // <0 = automatic; was 2.0:      // adaptive mode: headroom above the observed ready time
    var interpolate = true
    var modeExplicit = false
    var initialModeOverride = 0
    var dump = ""            // directory: write a few consecutive original/generated frames as PNG (diagnosis)
    var dumpAfter = 150      // frames to wait before dumping
    var collect = true       // background sample collector: auto-saves tricky motion clips + key S saves last ~1 s
    var sampleDir = NSHomeDirectory() + "/Library/Application Support/Macap/samples"
    var audio = ""
    var audioExplicit = false
    var log = NSHomeDirectory() + "/Library/Logs/Macap/stats.log"
    var seconds = 0.0
    var probeRestarts = 0   // --probe-delivery N: reopen the capture N times, 15 s apart, then quit (saves no settings)
    var maxWidth = 0         // 0 = highest available
    var maxWidthExplicit = false
    var preferCompressed = false // same size: take the format with the highest top frame rate (the MJPEG one on UVC cards)
    var rawUSB = false       // read UVC Bulk frames via root-owned helper in /usr/local/libexec + shared IOSurface ring
    var rawUSBExplicit = false
    var selftest = false     // offline self-test of raw-USB IPC, IOSurface lease, and helper ownership checks
    var file = ""            // simulate a device: play this video file in real time at ~30 fps
    var fileExplicit = false
    var tiles = 1            // 4 = 2x2 -> ~2K (2496x1404); 9 = 3x3 -> ~3K (3200x1800)
    var grid: Grid? = nil    // --grid cols rows tileW tileH overlapX overlapY (experiments)
    var origNative = false   // show originals at capture size instead of the working size
    var screenName = ""      // pick the output screen by name, e.g. "Studio Display"
    var vsync = true         // place frames on the display's refresh grid
    var audioGainDb = 20.0   // extra loudness in dB (capture card HDMI sound arrives very quiet)
    var audioGainExplicit = false
    var autoPass = false     // 60 fps capture: show a 60 fps game as is instead of interpolating (off: keys 2/3 always interpolate)
    var fps = 30.0           // capture frame rate to lock (60 = take the source as is, no interpolation needed)
    var fpsExplicit = false
    var audioVolume = 1.0    // 0 = process audio silently (testing)
    var audioVolumeExplicit = false
    var fullscreen = false   // --fullscreen: start directly in borderless fullscreen mode
    var upscale = UpscaleMode.off
    var upscaleExplicit = false
    var openMenu = false     // --open-menu: open the card-row menu right after launch (screenshots, timing)
    var trace = ""           // --trace <file.csv>: one row per picture with the scheduler's inputs and plan (docs/scheduler.md)
}

enum UpscaleMode: String { case off, metalfx }

enum Prefs {
    static let enabled: Bool = {
        let args = CommandLine.arguments
        if args.contains("--selftest") || args.contains("--list") || args.contains("--file") || args.contains("--replay") || args.contains("--check-update") || args.contains("--benchmark") || args.contains("--probe-delivery") || args.contains("--simulate") { return false }
        if ProcessInfo.processInfo.environment["CI_HEADLESS"] == "1" { return false }
        return true
    }()
    private static var ud: UserDefaults { .standard }
    static func saveMode(_ raw: Int) { guard enabled else { return }; ud.set(raw, forKey: "pref.mode") }
    static func saveUpscale(_ m: UpscaleMode) { guard enabled else { return }; ud.set(m.rawValue, forKey: "pref.upscale") }
    static func saveMaxWidth(_ w: Int) { guard enabled else { return }; ud.set(w, forKey: "pref.maxWidth") }
    static func saveDevice(_ name: String) { guard enabled else { return }; ud.set(name, forKey: "pref.device") }
    static func saveScreenName(_ name: String) { guard enabled else { return }; ud.set(name, forKey: "pref.screenName") }
    static func saveRawUSB(_ on: Bool) { guard enabled else { return }; ud.set(on, forKey: "pref.rawUSB") }
    static func saveAudioEnabled(_ on: Bool) { guard enabled else { return }; ud.set(on ? "auto" : "", forKey: "pref.audio") }
    static func saveAudioGainDb(_ db: Double) { guard enabled else { return }; ud.set(db, forKey: "pref.audioGainDb") }
    static func saveHudPinned(_ on: Bool) { guard enabled else { return }; ud.set(on, forKey: "pref.hudPinned") }
    static func loadHudPinned() -> Bool { enabled ? ud.bool(forKey: "pref.hudPinned") : false }
    /// The app was called CaptureInterp and then Maccap, both under the bundle id io.captureinterp.app.
    /// Copy its saved settings once so the rename does not reset them.
    static func migrateOldSettings() {
        guard enabled, !ud.bool(forKey: "pref.migrated"),
              let old = ud.persistentDomain(forName: "io.captureinterp.app") else { return }
        for (k, v) in old where k.hasPrefix("pref.") && ud.object(forKey: k) == nil { ud.set(v, forKey: k) }
        ud.set(true, forKey: "pref.migrated")
    }
    static func saveLanguage(_ l: Lang) { guard enabled else { return }; ud.set(l.rawValue, forKey: "pref.language") }
    static func loadLanguage() -> Lang? { enabled ? ud.string(forKey: "pref.language").flatMap(Lang.init) : nil }
}

enum Lang: String, CaseIterable {
    case en, zh, hi, es, ar, fr, ja
    /// Each language names itself, so a reader can find their own in the list.
    var name: String {
        switch self {
        case .en: return "English"
        case .zh: return "简体中文"
        case .hi: return "हिन्दी"
        case .es: return "Español"
        case .ar: return "العربية"
        case .fr: return "Français"
        case .ja: return "日本語"
        }
    }
    /// Saved choice, else the first system language Macap has. `--lang` overrides it for one run.
    static var current: Lang = Prefs.loadLanguage() ?? systemDefault
    static var systemDefault: Lang {
        for code in Locale.preferredLanguages { if let l = allCases.first(where: { code.hasPrefix($0.rawValue) }) { return l } }
        return .en
    }
    /// Resources/<code>.lproj/Localizable.strings, keyed by the English text. Chinese and English live in the code.
    private static var tables: [Lang: [String: String]] = [:]
    var table: [String: String] {
        if let t = Lang.tables[self] { return t }
        let t = Bundle.main.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: rawValue)
            .flatMap { NSDictionary(contentsOfFile: $0) as? [String: String] } ?? [:]
        Lang.tables[self] = t
        return t
    }
}

/// Every UI string goes through here. Chinese and English sit at the call site; other languages look up the English text.
/// With arguments, both texts are format strings (%@, %d) so translations can move the values.
func tr(_ zh: String, _ en: String, _ args: CVarArg...) -> String {
    let l = Lang.current
    let s = l == .zh ? zh : (l == .en ? en : l.table[en] ?? en)
    return args.isEmpty ? s : String(format: s, arguments: args)
}

func parseOptions() -> Options {
    var o = Options()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--list": o.list = true
        case "--device": o.device = it.next() ?? ""; o.deviceExplicit = true
        case "--window": o.device = WindowCapture.prefPrefix + (it.next() ?? WindowCapture.remotePlay); o.deviceExplicit = true
        case "--screen": o.screen = Int(it.next() ?? "") ?? 0; o.screenExplicit = true
        case "--offset": o.offsetMs = Double(it.next() ?? "") ?? o.offsetMs
        case "--steady-offset": o.followArrival = false
        case "--lead-ms": o.leadMs = Double(it.next() ?? "") ?? o.leadMs
        case "--steady": o.steady = true
        case "--legacy-pick": o.legacyPick = true
        case "--exact-repeat": o.exactRepeat = true
        case "--vote-pick": o.votePick = true
        case "--stepping": o.steady = false
        case "--hold-band": o.holdBandMs = Double(it.next() ?? "") ?? o.holdBandMs
        case "--margin": o.marginMs = Double(it.next() ?? "") ?? o.marginMs
        case "--no-interp": o.interpolate = false; o.modeExplicit = true
        case "--dump": o.dump = it.next() ?? ""
        case "--dump-after": o.dumpAfter = Int(it.next() ?? "") ?? 150
        case "--no-collect": o.collect = false
        case "--samples": o.sampleDir = it.next() ?? o.sampleDir
        case "--audio": o.audio = it.next() ?? ""; o.audioExplicit = true
        case "--log": o.log = it.next() ?? o.log
        case "--trace": o.trace = it.next() ?? ""
        case "--seconds": o.seconds = Double(it.next() ?? "") ?? 0
        case "--probe-delivery": o.probeRestarts = Int(it.next() ?? "") ?? 8
        case "--max-width": o.maxWidth = Int(it.next() ?? "") ?? 0; o.maxWidthExplicit = true
        case "--compressed": o.preferCompressed = true
        case "--raw-usb": o.rawUSB = true; o.rawUSBExplicit = true
        case "--no-raw-usb": o.rawUSB = false; o.rawUSBExplicit = true
        case "--selftest": o.selftest = true
        case "--file": o.file = it.next() ?? ""; o.fileExplicit = true
        case "--tiles": o.tiles = Int(it.next() ?? "") ?? 1; o.modeExplicit = true
        case "--orig-native": o.origNative = true
        case "--screen-name": o.screenName = it.next() ?? ""; o.screenNameExplicit = true
        case "--no-vsync": o.vsync = false
        case "--audio-volume": o.audioVolume = Double(it.next() ?? "") ?? 1.0; o.audioVolumeExplicit = true
        case "--auto-pass": o.autoPass = true
        case "--fps": o.fps = Double(it.next() ?? "") ?? 30; o.fpsExplicit = true
        case "--audio-gain": o.audioGainDb = Double(it.next() ?? "") ?? 0; o.audioGainExplicit = true
        case "--fullscreen": o.fullscreen = true
        case "--open-menu": o.openMenu = true
        case "--lang": if let l = Lang(rawValue: it.next() ?? "") { Lang.current = l }
        case "--upscale": o.upscale = UpscaleMode(rawValue: it.next() ?? "") ?? .off; o.upscaleExplicit = true
        case "--grid":
            let v = (0..<6).map { _ in Int(it.next() ?? "") ?? 0 }
            if v.allSatisfy({ $0 > 0 }) { o.grid = Grid(cols: v[0], rows: v[1], tileW: v[2], tileH: v[3], overlapX: v[4], overlapY: v[5]); o.tiles = v[0] * v[1]; o.modeExplicit = true }
        default: break
        }
    }
    if Prefs.enabled && !o.list && !o.selftest && !o.fileExplicit {
        let ud = UserDefaults.standard
        if !o.fpsExplicit {
            let savedFps = ud.double(forKey: "pref.fps")
            o.fps = savedFps > 0 ? savedFps : 60.0
        }
        if !o.modeExplicit {
            let savedMode = ud.integer(forKey: "pref.mode")
            o.initialModeOverride = (1...8).contains(savedMode) ? savedMode : 3 // Balanced out of the box
        }
        if !o.audioExplicit {
            o.audio = (ud.object(forKey: "pref.audio") as? String) ?? "auto"
        }
        if !o.audioGainExplicit, ud.object(forKey: "pref.audioGainDb") != nil {
            o.audioGainDb = ud.double(forKey: "pref.audioGainDb")
        }
        if !o.upscaleExplicit, let u = ud.string(forKey: "pref.upscale").flatMap(UpscaleMode.init) {
            o.upscale = u
        }
        if !o.maxWidthExplicit, ud.object(forKey: "pref.maxWidth") != nil {
            o.maxWidth = max(0, ud.integer(forKey: "pref.maxWidth"))
        }
        if !o.deviceExplicit, let dev = ud.string(forKey: "pref.device") {
            o.device = dev
        }
        if !o.screenExplicit && !o.screenNameExplicit, let scr = ud.string(forKey: "pref.screenName") {
            o.screenName = scr
        }
        if !o.rawUSBExplicit {
            if ud.object(forKey: "pref.rawUSB") != nil {
                o.rawUSB = ud.bool(forKey: "pref.rawUSB")
            } else {
                o.rawUSB = RawUVCCapture.verifyHelperBinary(RawUVCCapture.installedHelperPath).ok
            }
        }
    }
    // --raw-usb exists specifically for full 60 fps uncompressed capture; default to 60 unless --fps was given.
    if o.rawUSB && !o.fpsExplicit { o.fps = 60 }
    return o
}

Prefs.migrateOldSettings()
let opts = parseOptions()

let noDisplayDebug = ProcessInfo.processInfo.environment["CI_NO_DISPLAY"] == "1"

final class Log {
    static let shared = Log()
    private var handle: FileHandle?
    func open(_ path: String) {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // Keep every earlier session: the previous log moves to logs/<name>_<when it was last written>.log
        // instead of being overwritten (a whole evening of play used to be lost at the next start).
        if let attrs = try? fm.attributesOfItem(atPath: path), (attrs[.size] as? Int ?? 0) > 0, let when = attrs[.modificationDate] as? Date {
            let keep = dir + "/logs"
            try? fm.createDirectory(atPath: keep, withIntermediateDirectories: true)
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
            let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            try? fm.moveItem(atPath: path, toPath: "\(keep)/\(base)_\(f.string(from: when)).log")
        }
        fm.createFile(atPath: path, contents: nil)
        handle = FileHandle(forWritingAtPath: path)
        line("started: \(Log.clock(full: true))")
        atexit { Log.shared.flush() }
    }
    // Writing can stall for a second or more (seen with the log on a slow volume), so it must
    // never happen on the capture or processing threads: lines are handed to a background queue.
    private let writer = DispatchQueue(label: "log.writer", qos: .utility)
    func line(_ s: String) {
        writer.async {
            print(s)
            self.handle?.write((s + "\n").data(using: .utf8)!)
        }
    }
    /// Wall-clock time for log lines, so a stutter the player remembers can be found again.
    static func clock(full: Bool = false) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = full ? "yyyy-MM-dd HH:mm:ss" : "HH:mm:ss.SSS"
        return f.string(from: Date())
    }
    /// Blocks until everything logged so far is on disk (used before exiting).
    func flush() { writer.sync {} }
}

func audioDevices() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
}

/// Picks the audio input that belongs to the capture card. Pure, so --selftest can check it.
enum CaptureAudioMatch {
    struct Candidate { let name: String; let modelID: String; let uniqueID: String; let external: Bool }

    /// "UVC Camera VendorID_4057 ProductID_156" -> "0FD9:009C", the form USB audio puts in its modelID.
    static func usbID(videoModelID m: String) -> String? {
        func num(_ key: String) -> Int? {
            guard let r = m.range(of: key) else { return nil }
            return Int(m[r.upperBound...].prefix(while: \.isNumber))
        }
        guard let v = num("VendorID_"), let p = num("ProductID_") else { return nil }
        return String(format: "%04X:%04X", v, p)
    }

    static func isVirtualOrPhone(_ c: Candidate) -> Bool {
        ["iPhone", "iPad", "Virtual", "Oray", "WeMeet", "BlackHole", "MacBook"].contains { c.name.localizedCaseInsensitiveContains($0) }
            || ["iPhone", "iPad"].contains { c.modelID.localizedCaseInsensitiveContains($0) }
    }

    /// mode: "auto" or part of a device name. Returns the index into candidates.
    static func pick(mode: String, videoName: String, videoModelID: String, candidates: [Candidate]) -> Int? {
        func first(_ test: (Candidate) -> Bool) -> Int? { candidates.firstIndex(where: test) }
        guard mode == "auto" else { return mode.isEmpty ? nil : first { $0.name.localizedCaseInsensitiveContains(mode) } }
        // Same USB device as the picture: the card's audio may have a generic name such as "HDMI".
        if let id = usbID(videoModelID: videoModelID), let i = first({ $0.modelID.localizedCaseInsensitiveContains(id) }) { return i }
        if !videoName.isEmpty {
            let prefix = String(videoName.prefix(12))
            if let i = first({ $0.name.localizedCaseInsensitiveContains(prefix) }) { return i }
            if let i = first({ $0.modelID.localizedCaseInsensitiveContains(videoName) || $0.uniqueID.localizedCaseInsensitiveContains(videoName) }) { return i }
        }
        return first { $0.external && !isVirtualOrPhone($0) }
    }
}

/// Capture cards show up as external devices; in auto mode, ONLY select genuine external capture cards
/// and never surprise-open the user's built-in FaceTime or Continuity iPhone selfie camera.
func preferredVideoDevice(_ name: String) -> AVCaptureDevice? {
    let devs = videoDevices()
    if !name.isEmpty { return devs.first { $0.localizedName.localizedCaseInsensitiveContains(name) } }
    // A Continuity iPhone reports deviceType .external and carries the phone's own name ("aaaa Camera"),
    // so names alone let it through; isContinuityCamera, the model ID and the maker identify it.
    func isBuiltInOrVirtualOrPhone(_ d: AVCaptureDevice) -> Bool {
        if d.isContinuityCamera || d.manufacturer == "Apple Inc." { return true }
        if ["iPhone", "iPad"].contains(where: { d.modelID.hasPrefix($0) }) { return true }
        return ["OBS", "iPhone", "iPad", "Virtual", "MacBook", "FaceTime", "Continuity", "Desk View"].contains {
            d.localizedName.localizedCaseInsensitiveContains($0)
        }
    }
    return devs.first { $0.deviceType == .external && !isBuiltInOrVirtualOrPhone($0) }
}

func videoDevices() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                     mediaType: .video, position: .unspecified).devices
}

func fourCC(_ v: OSType) -> String {
    let b = [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)]
    return String(bytes: b, encoding: .ascii) ?? "\(v)"
}

if !opts.list && !opts.selftest && !CommandLine.arguments.contains("--replay") && !CommandLine.arguments.contains("--check-update") && !CommandLine.arguments.contains("--benchmark") && !CommandLine.arguments.contains("--simulate") { Log.shared.open(opts.log) }   // replay must not rotate the running app's log

if opts.list {
    for d in videoDevices() {
        Log.shared.line("VIDEO DEVICE \(d.localizedName)\(d.deviceType == .external ? "  [external]" : "")")
        var seen = Set<String>()
        for f in d.formats {
            let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = fourCC(CMFormatDescriptionGetMediaSubType(f.formatDescription))
            let fps = f.videoSupportedFrameRateRanges.map { Int($0.maxFrameRate.rounded()) }.max() ?? 0
            let key = "  \(dim.width)x\(dim.height) \(sub) up to \(fps) fps"
            if seen.insert(key).inserted { Log.shared.line(key) }
        }
    }
    for d in audioDevices() { Log.shared.line("AUDIO DEVICE \(d.localizedName)") }
    Log.shared.flush(); exit(0)
}

// MARK: - Helpers

let hostClock = CMClockGetHostTimeClock()
func hostNow() -> CMTime { CMClockGetTime(hostClock) }
func ms(_ t: CMTime) -> Double { CMTimeGetSeconds(t) * 1000.0 }

func makeSample(_ pb: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
    var fmt: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt) == noErr,
          let fmt else { return nil }
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sb: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt,
                                             sampleTiming: &timing, sampleBufferOut: &sb)
    return sb
}

/// Generated frames must carry the same colour tags as the originals, or the display
/// treats alternate frames differently and the picture flickers.
func copyColor(from src: CVPixelBuffer, to dst: CVPixelBuffer) {
    if let att = CVBufferCopyAttachments(src, .shouldPropagate) { CVBufferSetAttachments(dst, att, .shouldPropagate) }
}

/// Mean of each byte channel of a BGRA buffer (sparse sample): B, G, R, A.
func meanBGRA(_ pb: CVPixelBuffer) -> [Double] {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let b = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return [-1, -1, -1, -1] }
    let bpr = CVPixelBufferGetBytesPerRow(pb), w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    var s = [0, 0, 0, 0], n = 0
    for y in stride(from: 0, to: h, by: 16) { for x in stride(from: 0, to: w, by: 16) { for c in 0..<4 { s[c] += Int(b[y * bpr + x * 4 + c]) }; n += 1 } }
    return s.map { Double($0) / Double(max(1, n)) }
}

/// Sparse comparison of two same-size BGRA buffers (green channel): mean |a-b|, and each one's mean horizontal gradient.
func compareBGRA(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> (diff: Double, gradA: Double, gradB: Double) {
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    guard let pa = CVPixelBufferGetBaseAddress(a)?.assumingMemoryBound(to: UInt8.self), let pb = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self) else { return (-1, -1, -1) }
    let ra = CVPixelBufferGetBytesPerRow(a), rb = CVPixelBufferGetBytesPerRow(b), w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
    var d = 0, ga = 0, gb = 0, n = 0
    for y in stride(from: 8, to: h - 8, by: 9) { for x in stride(from: 8, to: w - 8, by: 7) {
        let va = Int(pa[y * ra + x * 4 + 1]), vb = Int(pb[y * rb + x * 4 + 1])
        d += abs(va - vb); ga += abs(va - Int(pa[y * ra + (x + 1) * 4 + 1])); gb += abs(vb - Int(pb[y * rb + (x + 1) * 4 + 1])); n += 1 } }
    return (Double(d) / Double(n), Double(ga) / Double(n), Double(gb) / Double(n))
}

let dumpContext = CIContext()
let dumpQueue = DispatchQueue(label: "dump", qos: .utility)
func savePNG(_ pb: CVPixelBuffer, _ path: String) {
    let img = CIImage(cvPixelBuffer: pb)
    try? dumpContext.writePNGRepresentation(of: img, to: URL(fileURLWithPath: path), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
}

func meanLuma(_ pb: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let b = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else { return -1 }
    let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
    var sum = 0, n = 0
    for y in stride(from: 0, to: h, by: 16) { for x in stride(from: 0, to: w, by: 16) { sum += Int(b[y * bpr + x]); n += 1 } }
    return Double(sum) / Double(max(1, n))
}

/// Reuses IOSurface-backed buffers instead of allocating new ones for every frame.
final class BufferPool {
    private var pool: CVPixelBufferPool?
    init(width: Int, height: Int, format: OSType, attrs: [String: Any]) {
        var a = attrs
        a[kCVPixelBufferWidthKey as String] = width
        a[kCVPixelBufferHeightKey as String] = height
        a[kCVPixelBufferPixelFormatTypeKey as String] = format
        a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &pool)
    }
    func get() -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }
}

func pixelFormat(of attrs: [String: Any]) -> OSType {
    let raw = attrs[kCVPixelBufferPixelFormatTypeKey as String]
    return (raw as? OSType) ?? (raw as? [OSType])?.first ?? (raw as? NSNumber)?.uint32Value
        ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
}

func percentile(_ v: [Double], _ p: Double) -> Double {
    guard !v.isEmpty else { return -1 }
    let s = v.sorted()
    return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded(.up)))]
}

/// MetalFX spatial upscale of a displayed BGRA frame to the display's pixel size, in place of the display layer's plain stretch.
final class SpatialUpscaler {
    private let lock = NSLock()
    private var _mode: UpscaleMode
    var mode: UpscaleMode {
        get { lock.lock(); defer { lock.unlock() }; return _mode }
        set { lock.lock(); _mode = newValue; lock.unlock() }
    }
    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private var cache: CVMetalTextureCache?
    private var scaler: MTLFXSpatialScaler?
    private var scaled: MTLTexture?   // the scaler only writes private-storage textures, so it scales here and blits into the IOSurface
    private var pool: BufferPool?
    private(set) var key = (inW: 0, inH: 0, outW: 0, outH: 0)
    private var failed = false
    private(set) var lastSkip = "no frame yet"
    var gpuMs: [Double] = [], wallMs: [Double] = []

    init(mode: UpscaleMode) {
        _mode = mode
        if let device { CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) }
        Log.shared.line("upscale: \(mode.rawValue)")
    }

    /// nil = show the source unchanged (off, not BGRA, not smaller than the target, or a Metal failure).
    func upscale(_ src: CVPixelBuffer, to target: (w: Int, h: Int)) -> CVPixelBuffer? {
        guard mode == .metalfx else { return nil }
        let inW = CVPixelBufferGetWidth(src), inH = CVPixelBufferGetHeight(src)
        guard CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA else { lastSkip = "source not 32BGRA"; return nil }
        guard target.w > inW && target.h > inH else { lastSkip = "target \(target.w)x\(target.h) not larger than \(inW)x\(inH)"; return nil }
        let t0 = CACurrentMediaTime()
        guard let device, let queue, let cache else { return fail("no Metal device") }
        CVMetalTextureCacheFlush(cache, 0)
        if key != (inW, inH, target.w, target.h) {
            key = (inW, inH, target.w, target.h); scaler = nil; scaled = nil; pool = nil
            let d = MTLFXSpatialScalerDescriptor()
            d.inputWidth = inW; d.inputHeight = inH; d.outputWidth = target.w; d.outputHeight = target.h
            d.colorTextureFormat = .bgra8Unorm; d.outputTextureFormat = .bgra8Unorm
            d.colorProcessingMode = .perceptual   // frames hold sRGB-encoded values
            guard let s = d.makeSpatialScaler(device: device) else { return fail("makeSpatialScaler \(inW)x\(inH)->\(target.w)x\(target.h)") }
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: target.w, height: target.h, mipmapped: false)
            td.storageMode = .private; td.usage = s.outputTextureUsage
            guard let tex = device.makeTexture(descriptor: td) else { return fail("output texture") }
            scaler = s; scaled = tex
            pool = BufferPool(width: target.w, height: target.h, format: kCVPixelFormatType_32BGRA, attrs: [kCVPixelBufferMetalCompatibilityKey as String: true])
            Log.shared.line("upscale: metalfx scaler \(inW)x\(inH)->\(target.w)x\(target.h)")
        }
        guard let scaler, let scaled, let pool else { return nil }   // this size already failed and was logged
        guard let out = pool.get() else { return fail("output buffer") }
        guard let inT = texture(src, cache, scaler.colorTextureUsage), let outT = texture(out, cache, [.shaderRead]),
              let inTex = CVMetalTextureGetTexture(inT), let outTex = CVMetalTextureGetTexture(outT),
              let cb = queue.makeCommandBuffer() else { return fail("textures") }
        scaler.colorTexture = inTex; scaler.outputTexture = scaled
        scaler.inputContentWidth = inW; scaler.inputContentHeight = inH
        scaler.encode(commandBuffer: cb)
        guard let blit = cb.makeBlitCommandEncoder() else { return fail("blit encoder") }
        blit.copy(from: scaled, to: outTex); blit.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        guard cb.status == .completed else { return fail("command buffer \(cb.error.map { "\($0)" } ?? "status \(cb.status.rawValue)")") }
        gpuMs.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
        wallMs.append((CACurrentMediaTime() - t0) * 1000)
        copyColor(from: src, to: out)
        return out
    }

    private func texture(_ pb: CVPixelBuffer, _ cache: CVMetalTextureCache, _ usage: MTLTextureUsage) -> CVMetalTexture? {
        var t: CVMetalTexture?
        let attrs = [kCVMetalTextureUsage as String: NSNumber(value: usage.rawValue)] as CFDictionary
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, attrs, .bgra8Unorm, CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &t) == kCVReturnSuccess else { return nil }
        return t
    }

    private func fail(_ why: String) -> CVPixelBuffer? {
        lastSkip = why
        if !failed { failed = true; Log.shared.line("upscale failed: \(why); showing frames unscaled") }
        return nil
    }
}

// MARK: - Interpolator (Apple low-latency frame interpolation at <= 1280x720)

final class Interpolator {
    let width: Int, height: Int
    private let config: VTLowLatencyFrameInterpolationConfiguration
    private let processor = VTFrameProcessor()
    private var transfer: VTPixelTransferSession?
    private let srcAttrs: [String: Any]
    private let dstAttrs: [String: Any]

    init?(sourceWidth: Int, sourceHeight: Int) {
        // macOS 26 accepts 16:9 up to 1280x720; keep inside that box, even dimensions.
        let scale = min(1.0, min(1280.0 / Double(sourceWidth), 720.0 / Double(sourceHeight)))
        width = max(2, Int(Double(sourceWidth) * scale) & ~1)
        height = max(2, Int(Double(sourceHeight) * scale) & ~1)
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported,
              let c = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height,
                                                                   numberOfInterpolatedFrames: 1) else { return nil }
        config = c
        srcAttrs = c.sourcePixelBufferAttributes
        dstAttrs = c.destinationPixelBufferAttributes
        do { try processor.startSession(configuration: c) } catch {
            Log.shared.line("interp session failed: \(error.localizedDescription)")
            return nil
        }
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
    }

    private lazy var srcPool = BufferPool(width: width, height: height, format: pixelFormat(of: srcAttrs), attrs: srcAttrs)
    private lazy var dstPool = BufferPool(width: width, height: height, format: pixelFormat(of: dstAttrs), attrs: dstAttrs)

    /// Scale a captured frame into the interpolation input size.
    func prepare(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let transfer, let dst = srcPool.get() else { return nil }
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: dst) == noErr else { return nil }
        copyColor(from: source, to: dst)
        return dst
    }

    /// Blocking: returns the midpoint frame between previous and current.
    func midpoint(previous: CVPixelBuffer, current: CVPixelBuffer, previousPTS: CMTime, currentPTS: CMTime) -> CVPixelBuffer? {
        guard let dst = dstPool.get(),
              let fa = VTFrameProcessorFrame(buffer: previous, presentationTimeStamp: previousPTS),
              let fb = VTFrameProcessorFrame(buffer: current, presentationTimeStamp: currentPTS) else { return nil }
        let mid = CMTimeAdd(previousPTS, CMTimeMultiplyByFloat64(CMTimeSubtract(currentPTS, previousPTS), multiplier: 0.5))
        guard let fd = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: mid),
              let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: fb, previousFrame: fa,
                                                                    interpolationPhase: [0.5], destinationFrames: [fd]) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        processor.process(parameters: params) { _, error in
            ok = error == nil
            if let error { Log.shared.line("interp error: \(error.localizedDescription)") }
            sem.signal()
        }
        sem.wait()
        copyColor(from: current, to: dst)
        return ok ? dst : nil
    }
}

// MARK: - Tiled interpolator (grid of overlapping tiles, cross-faded)

struct Grid {
    var cols = 2, rows = 2, tileW = 1280, tileH = 720, overlapX = 64, overlapY = 36
    var workW: Int { cols * tileW - (cols - 1) * overlapX }
    var workH: Int { rows * tileH - (rows - 1) * overlapY }
    static let k2 = Grid()                                                              // 2496 x 1404
    static let k3 = Grid(cols: 3, rows: 3, tileW: 1120, tileH: 632, overlapX: 80, overlapY: 48)   // 3200 x 1800
    static let k3s = Grid(cols: 3, rows: 3, tileW: 960, tileH: 540, overlapX: 64, overlapY: 36)   // 2752 x 1548
}

/// The system engine accepts about 1280x720 per pass on macOS 26. Overlapping tiles
/// cover a larger working frame; overlaps are cross-faded to hide seams.
final class TiledInterpolator {
    let g: Grid
    private var configs: [VTLowLatencyFrameInterpolationConfiguration] = []
    private var processors: [VTFrameProcessor] = []
    private var transfer: VTPixelTransferSession?
    private var format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private var srcAttrs: [String: Any] = [:]
    private var dstAttrs: [String: Any] = [:]
    private var rowA: [UInt8], rowB: [UInt8]
    /// Mean absolute luma difference between neighbouring tiles inside the overlaps (0-255); for comparison,
    /// `lastTextureDiff` is the same measure between adjacent pixel columns of one tile (natural detail level).
    private(set) var lastSeamDiff = 0.0, lastTextureDiff = 0.0

    init?(_ grid: Grid) {
        g = grid
        rowA = [UInt8](repeating: 0, count: max(2, grid.workW))
        rowB = [UInt8](repeating: 0, count: max(2, grid.workW))
        // NV12 chroma is interleaved at half size: everything must be even, and overlaps must leave a body.
        guard g.cols >= 1, g.rows >= 1, g.tileW % 2 == 0, g.tileH % 2 == 0, g.overlapX % 4 == 0, g.overlapY % 4 == 0,
              g.overlapX >= 4, g.overlapY >= 4, g.overlapX * 2 <= g.tileW, g.overlapY * 2 <= g.tileH else {
            Log.shared.line("invalid grid: sizes must be even, overlaps multiples of 4 and at most half a tile"); return nil
        }
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported else { return nil }
        for _ in 0..<(g.cols * g.rows) {
            guard let c = VTLowLatencyFrameInterpolationConfiguration(frameWidth: g.tileW, frameHeight: g.tileH,
                                                                      numberOfInterpolatedFrames: 1) else { return nil }
            let p = VTFrameProcessor()
            do { try p.startSession(configuration: c) } catch {
                Log.shared.line("tile session failed: \(error.localizedDescription)")
                for started in processors { started.endSession() }
                return nil
            }
            configs.append(c); processors.append(p)
        }
        srcAttrs = configs[0].sourcePixelBufferAttributes
        dstAttrs = configs[0].destinationPixelBufferAttributes
        let raw = srcAttrs[kCVPixelBufferPixelFormatTypeKey as String]
        format = (raw as? OSType) ?? (raw as? [OSType])?.first ?? (raw as? NSNumber)?.uint32Value ?? format
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
            Log.shared.line("tile mode needs 8-bit NV12, engine wants \(fourCC(format))"); return nil
        }
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
    }

    private lazy var workPool = BufferPool(width: g.workW, height: g.workH, format: format, attrs: [:])
    private lazy var tileSrcPool = BufferPool(width: g.tileW, height: g.tileH, format: format, attrs: srcAttrs)
    private lazy var tileDstPool = BufferPool(width: g.tileW, height: g.tileH, format: format, attrs: dstAttrs)

    /// Where the time of the last frame went, ms: scale, cut into tiles, engine, stitch.
    private(set) var lastScaleMs = 0.0, lastCropMs = 0.0, lastEngineMs = 0.0, lastStitchMs = 0.0

    /// Scale the captured frame to the working size.
    func work(from source: CVPixelBuffer) -> CVPixelBuffer? {
        let t0 = CACurrentMediaTime(); defer { lastScaleMs = (CACurrentMediaTime() - t0) * 1000 }
        guard let transfer, let dst = workPool.get() else { return nil }
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: dst) == noErr else { return nil }
        copyColor(from: source, to: dst)
        return dst
    }

    /// Cut the working frame into overlapping tiles, row-major.
    func crop(_ work: CVPixelBuffer) -> [CVPixelBuffer]? {
        let t0 = CACurrentMediaTime(); defer { lastCropMs = (CACurrentMediaTime() - t0) * 1000 }
        var tiles: [CVPixelBuffer] = []
        CVPixelBufferLockBaseAddress(work, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(work, .readOnly) }
        for _ in 0..<(g.rows * g.cols) { guard let t = tileSrcPool.get() else { return nil }; tiles.append(t) }
        let all = tiles, g = self.g
        // Plain memory copies: one tile per core.
        DispatchQueue.concurrentPerform(iterations: all.count) { i in
            do {
                let ty = i / g.cols, tx = i % g.cols, t = all[i]
                CVPixelBufferLockBaseAddress(t, [])
                for plane in 0..<2 {
                    let div = plane == 0 ? 1 : 2
                    guard let sb = CVPixelBufferGetBaseAddressOfPlane(work, plane), let db = CVPixelBufferGetBaseAddressOfPlane(t, plane) else { continue }
                    let sbpr = CVPixelBufferGetBytesPerRowOfPlane(work, plane), dbpr = CVPixelBufferGetBytesPerRowOfPlane(t, plane)
                    let x0 = tx * (g.tileW - g.overlapX)             // bytes: luma 1 per px, chroma 2 per half px
                    let y0 = ty * (g.tileH - g.overlapY) / div
                    for y in 0..<(g.tileH / div) { memcpy(db + y * dbpr, sb + (y0 + y) * sbpr + x0, g.tileW) }
                }
                CVPixelBufferUnlockBaseAddress(t, [])
            }
        }
        return tiles
    }

    /// Blocking: interpolate all tiles at once and stitch the midpoint frame.
    func midpoint(previous: [CVPixelBuffer], current: [CVPixelBuffer], previousPTS: CMTime, currentPTS: CMTime, like: CVPixelBuffer) -> CVPixelBuffer? {
        let mid = CMTimeAdd(previousPTS, CMTimeMultiplyByFloat64(CMTimeSubtract(currentPTS, previousPTS), multiplier: 0.5))
        var outs: [CVPixelBuffer] = []
        let group = DispatchGroup()
        let lock = NSLock()
        var failed = false
        for i in 0..<processors.count {
            guard let dst = tileDstPool.get(),
                  let fa = VTFrameProcessorFrame(buffer: previous[i], presentationTimeStamp: previousPTS),
                  let fb = VTFrameProcessorFrame(buffer: current[i], presentationTimeStamp: currentPTS),
                  let fd = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: mid),
                  let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: fb, previousFrame: fa,
                                                                        interpolationPhase: [0.5], destinationFrames: [fd]) else { return nil }
            outs.append(dst)
            group.enter()
            processors[i].process(parameters: params) { _, error in
                if let error { lock.lock(); failed = true; lock.unlock(); Log.shared.line("tile error: \(error.localizedDescription)") }
                group.leave()
            }
        }
        let tEngine = CACurrentMediaTime()
        group.wait()
        let tStitch = CACurrentMediaTime()
        lastEngineMs = (tStitch - tEngine) * 1000
        guard !failed, let out = stitch(outs) else { return nil }
        lastStitchMs = (CACurrentMediaTime() - tStitch) * 1000
        copyColor(from: like, to: out)
        return out
    }

    /// Reassemble the tiles; cross-fade linearly across the overlaps.
    private func stitch(_ t: [CVPixelBuffer]) -> CVPixelBuffer? {
        guard let out = workPool.get() else { return nil }
        for b in t { CVPixelBufferLockBaseAddress(b, .readOnly) }
        CVPixelBufferLockBaseAddress(out, [])
        defer {
            CVPixelBufferUnlockBaseAddress(out, [])
            for b in t { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        }
        let cols = g.cols, tileRows = g.rows
        for plane in 0..<2 {
            let div = plane == 0 ? 1 : 2
            let step = plane == 0 ? 1 : 2                      // bytes per horizontal sample
            let rows = g.tileH / div, ovY = g.overlapY / div, outRows = g.workH / div, pitchY = rows - ovY
            let tw = g.tileW, ovBytes = g.overlapX, pitchX = tw - ovBytes, ovSamples = ovBytes / step
            guard let ob = CVPixelBufferGetBaseAddressOfPlane(out, plane)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let obpr = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
            var base0: [UnsafeMutablePointer<UInt8>] = [], bpr0: [Int] = []
            for b in t {
                guard let p = CVPixelBufferGetBaseAddressOfPlane(b, plane)?.assumingMemoryBound(to: UInt8.self) else { return nil }
                base0.append(p); bpr0.append(CVPixelBufferGetBytesPerRowOfPlane(b, plane))
            }
            let base = base0, bpr = bpr0
            if plane == 0 {   // how much do neighbouring tiles disagree where they overlap?
                var seam = 0, tex = 0, n = 0
                if cols > 1 {
                    for y in stride(from: 0, to: rows, by: 6) {
                        let l = base[0] + y * bpr[0], r = base[1] + y * bpr[1]
                        for i in stride(from: 0, to: ovBytes, by: 2) {
                            seam += abs(Int(l[pitchX + i]) - Int(r[i])); tex += abs(Int(l[pitchX + i]) - Int(l[pitchX + i - 1])); n += 1
                        }
                    }
                }
                if tileRows > 1 {
                    for x in stride(from: 0, to: tw, by: 6) {
                        for j in stride(from: 0, to: ovY, by: 2) {
                            let a = Int(base[0][(pitchY + j) * bpr[0] + x])
                            seam += abs(a - Int(base[cols][j * bpr[cols] + x])); tex += abs(a - Int(base[0][(pitchY + j - 1) * bpr[0] + x])); n += 1
                        }
                    }
                }
                lastSeamDiff = Double(seam) / Double(max(1, n)); lastTextureDiff = Double(tex) / Double(max(1, n))
            }
            // One full-width output row from tile row `tr`, local row `ly`.
            func hrow(_ dst: UnsafeMutablePointer<UInt8>, _ tr: Int, _ ly: Int) {
                for c in 0..<cols {
                    let src = base[tr * cols + c] + ly * bpr[tr * cols + c]
                    let from = c == 0 ? 0 : ovBytes, to = c == cols - 1 ? tw : pitchX
                    memcpy(dst + c * pitchX + from, src + from, to - from)
                    if c < cols - 1 {
                        let r = base[tr * cols + c + 1] + ly * bpr[tr * cols + c + 1]
                        for i in 0..<ovSamples {
                            let wr = 2 * i + 1, wl = 2 * ovSamples - wr
                            for k in (i * step)..<(i * step + step) {
                                dst[(c + 1) * pitchX + k] = UInt8((Int(src[pitchX + k]) * wl + Int(r[k]) * wr + ovSamples) / (2 * ovSamples))
                            }
                        }
                    }
                }
            }
            // Rows are independent: split the frame into bands, one per core, each with its own scratch rows.
            let bands = 8, workW = g.workW
            DispatchQueue.concurrentPerform(iterations: bands) { bi in
                let ra = UnsafeMutablePointer<UInt8>.allocate(capacity: max(2, workW)), rb = UnsafeMutablePointer<UInt8>.allocate(capacity: max(2, workW))
                defer { ra.deallocate(); rb.deallocate() }
                do {
                    for y in (outRows * bi / bands)..<(outRows * (bi + 1) / bands) {
                        let dst = ob + y * obpr
                        let tr = min(tileRows - 1, y / pitchY)        // lower of the tile rows covering y
                        let ly = y - tr * pitchY
                        if tr > 0 && ly < ovY {                        // also covered by the row above
                            hrow(ra, tr - 1, ly + pitchY)
                            hrow(rb, tr, ly)
                            let wb = 2 * ly + 1, wt = 2 * ovY - wb
                            for x in 0..<workW { dst[x] = UInt8((Int(ra[x]) * wt + Int(rb[x]) * wb + ovY) / (2 * ovY)) }
                        } else {
                            hrow(dst, tr, ly)
                        }
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Audio (delayed to match the picture)

/// Plays the capture device's sound later by the same amount the picture is held,
/// so sound and picture stay together.
final class AudioDelay: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    // AVAudioEngine player: buffers are queued behind a block of silence as long as the picture's hold.
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var wantedDelayMs = 0.0, delayMs = 0.0
    private var format: AVAudioFormat?
    private var scheduled: Int64 = 0            // frames handed to the player since the last (re)start
    private var needsRestart = true
    private var stopped = false
    private var gainDb = opts.audioGainDb
    private var volume = Float(opts.audioVolume)
    private var baseline: Double?, excess: [Double] = []     // backlog above the nominal delay: normal value, recent readings
    private var lastCheck = hostNow()
    private(set) var buffers = 0, resyncs = 0, failures = 0
    weak var session: AVCaptureSession?
    private var dbg = ""
    private var limiter: Limiter?, shifter: DelayShift?, soundRate = 0.0
    private var shifts = 0
    private var peakIn: Float = 0, lowestGain: Float = 1     // since the last snapshot, for the log
    private var cfgObserver: NSObjectProtocol?

    init(gainDb: Double = opts.audioGainDb, volume: Double = opts.audioVolume) {
        self.gainDb = gainDb
        self.volume = Float(volume)
        super.init()
        engine.attach(player)
        cfgObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.lock.lock(); self?.needsRestart = true; self?.lock.unlock()      // output device changed
        }
    }

    deinit {
        if let cfgObserver { NotificationCenter.default.removeObserver(cfgObserver) }
    }

    func setDelay(_ ms: Double) { lock.lock(); wantedDelayMs = ms; lock.unlock() }
    func updateLevel(gainDb newGain: Double, volume newVol: Double) {
        let vf = Float(newVol)
        lock.lock()
        gainDb = newGain
        volume = vf
        let running = !stopped && engine.isRunning
        lock.unlock()
        if running { player.volume = vf }
    }
    func takeSnapshot() -> (buffers: Int, resyncs: Int, failures: Int, delay: Double, dbg: String) {
        lock.lock(); defer { lock.unlock() }
        let level = String(format: "input peak %.1f dB, limiter %.1f dB, delay shifts %d, ", 20 * log10(max(peakIn, 1e-5)), 20 * log10(lowestGain), shifts)
        let snap = (buffers, resyncs, failures, delayMs, level + dbg)
        buffers = 0; resyncs = 0; failures = 0; peakIn = 0; lowestGain = 1; shifts = 0
        return snap
    }

    private func restart(_ fmt: AVAudioFormat, delay: Double) -> Bool {
        player.stop()
        if format != fmt || !engine.isRunning {
            engine.stop()
            engine.connect(player, to: engine.mainMixerNode, format: fmt)
            do { try engine.start() } catch {
                lock.lock(); dbg = "engine start failed: \(error.localizedDescription)"; lock.unlock()
                return false
            }
            format = fmt
        }
        lock.lock(); let curVol = volume; lock.unlock()
        player.volume = curVol
        scheduled = 0
        baseline = nil; excess = []; lastCheck = hostNow()
        let n = AVAudioFrameCount(max(1, fmt.sampleRate * min(500, max(0, delay.isFinite ? delay : 0)) / 1000))   // never trust the delay blindly: an absurd value overflowed here
        if let silence = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n) {
            silence.frameLength = n
            let abl = UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList)
            for b in abl { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            player.scheduleBuffer(silence); scheduled += Int64(n)
        }
        player.play()
        return true
    }

    private func depthMs(_ fmt: AVAudioFormat) -> Double? {
        guard let rt = player.lastRenderTime, let pt = player.playerTime(forNodeTime: rt) else { return nil }
        return Double(scheduled - pt.sampleTime) / fmt.sampleRate * 1000
    }

    private lazy var rawStereoFmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)

    func stopEngine() {
        lock.lock()
        stopped = true
        lock.unlock()
        player.stop()
        if engine.isRunning { engine.stop() }
    }

    func ingestPCM16Stereo(_ data: Data) {
        let frames = data.count / 4
        guard frames > 0, let fmt = rawStereoFmt,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)),
              let ch = buf.floatChannelData else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        let left = ch[0], right = ch[1]
        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let l = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int16.self))
                let r = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self))
                left[i] = Float(l) * scale
                right[i] = Float(r) * scale
            }
        }
        enqueuePCMBuffer(buf, fmt: fmt)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let fd = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let fmt = AVAudioFormat(cmAudioFormatDescription: fd)
        let n = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n) else { return }
        buf.frameLength = n
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(n), into: buf.mutableAudioBufferList) == noErr else {
            lock.lock(); failures += 1; lock.unlock(); return
        }
        enqueuePCMBuffer(buf, fmt: fmt)
    }

    private func enqueuePCMBuffer(_ input: AVAudioPCMBuffer, fmt: AVAudioFormat) {
        // Only this format is processed (every capture card seen so far delivers it); others play as they come.
        let floats = fmt.commonFormat == .pcmFormatFloat32 && !fmt.isInterleaved ? input.floatChannelData : nil
        let channels = Int(fmt.channelCount), rate = fmt.sampleRate
        let lookaheadMs = floats == nil ? 0 : Limiter.lookaheadMs      // the limiter already holds the sound this long
        lock.lock()
        if stopped { lock.unlock(); return }
        let curGainDb = gainDb
        var restartNow = needsRestart || format != fmt
        // Follow the picture's hold: small changes by playing slightly faster or slower, large ones (a new mode) at once.
        let change = wantedDelayMs - delayMs
        var move = 0.0
        if restartNow || abs(change) > (floats == nil ? 12 : 60) {
            restartNow = true; delayMs = wantedDelayMs
        } else if floats != nil, abs(change) > 6, shifter?.busy == false {
            move = change; delayMs = wantedDelayMs
        }
        let delay = delayMs - lookaheadMs
        needsRestart = false
        lock.unlock()
        // The audio device's clock drifts against the output's, which slowly changes the backlog.
        let now = hostNow()
        if !restartNow, move == 0, shifter?.busy != true, CMTimeGetSeconds(CMTimeSubtract(now, lastCheck)) > 2 {
            lastCheck = now
            if let d = depthMs(fmt) {
                // Measured backlog sits about 50 ms above the nominal delay when healthy.
                if d < delay + 10 || d > delay + 95 { restartNow = true; lock.lock(); resyncs += 1; lock.unlock() }
                excess.append(d - delay)
                if excess.count == 8 {
                    // One reading is off by up to a buffer, so compare averages.
                    let mean = excess.reduce(0, +) / 8
                    excess = []
                    if let baseline { if floats != nil, abs(mean - baseline) > 4 { move = baseline - mean } } else { baseline = mean }
                }
            }
        }
        if restartNow, !restart(fmt, delay: delay) {
            lock.lock(); failures += 1; needsRestart = true; lock.unlock(); return
        }

        var buf = input, peak: Float = 0, lowest: Float = 1
        if let floats {
            let ch = (0..<channels).map { floats[$0] }
            for p in ch { var m: Float = 0; vDSP_maxmgv(p, 1, &m, vDSP_Length(input.frameLength)); peak = max(peak, m) }
            if limiter?.channels != channels || soundRate != rate {
                limiter = Limiter(sampleRate: rate, channels: channels); shifter = nil; soundRate = rate
            }
            if shifter == nil || restartNow { shifter = DelayShift(channels: channels) }
            if move != 0 {
                shifter!.shift(by: Int((move * rate / 1000).rounded()), fast: abs(move) > 15)
                excess = []
                lock.lock(); shifts += 1; lock.unlock()
            }
            let out = shifter!.process(ch, frames: Int(input.frameLength))
            let n = out[0].count
            guard n > 0, let made = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)), let to = made.floatChannelData else { return }
            made.frameLength = AVAudioFrameCount(n)
            for c in 0..<channels { out[c].withUnsafeBufferPointer { to[c].update(from: $0.baseAddress!, count: n) } }
            // Many HDMI capture cards hand over sound far below normal level: amplify, and turn loud passages down
            // smoothly. "Original level" keeps the samples as they are.
            lowest = limiter!.process((0..<channels).map { to[$0] }, frames: n,
                                      gain: Float(pow(10.0, curGainDb / 20.0)), ceiling: curGainDb > 0 ? 0.89 : 1)
            buf = made
        }
        player.scheduleBuffer(buf); scheduled += Int64(buf.frameLength)
        let dbgLine = "queued \(Int(depthMs(fmt) ?? -1)) ms, engine \(engine.isRunning), playing \(player.isPlaying), \(Int(rate)) Hz x\(channels) \(fmt.commonFormat == .pcmFormatFloat32 ? "f32" : "other") \(fmt.isInterleaved ? "interleaved" : "planar")"
        lock.lock(); buffers += 1; dbg = dbgLine; peakIn = max(peakIn, peak); lowestGain = min(lowestGain, lowest); lock.unlock()
    }
}

// MARK: - Modes

enum Mode: Int {
    case pass = 1      // show frames as they arrive
    case single = 2    // 30 -> 60, generated frames computed at 720p
    case tiled = 3     // 30 -> 60, 2x2 tiles, everything at ~2K
    // 4-6 were the RIFE modes (removed after 1.0.6); a saved 4-6 starts in Balanced.
    case tiledHigh = 7     // 30 -> 60, 3x3 tiles, everything at ~3K (3200x1800); wants a 4K capture and a fast Mac
    case tiledMid = 8      // 30 -> 60, 3x3 small tiles at 2752x1548: a little more detail than a 2K capture holds
    /// Number keys and menus, in order. The raw values stay as they were: saved settings and --mode use them.
    static let byKey: [Mode] = [.pass, .single, .tiled, .tiledMid, .tiledHigh]
    var key: Int { (Mode.byKey.firstIndex(of: self) ?? -1) + 1 }
    var isTiled: Bool { self == .tiled || self == .tiledMid || self == .tiledHigh }
    var grid: Grid {
        switch self {
        case .tiledMid: return .k3s
        case .tiledHigh: return .k3
        default: return opts.grid ?? (opts.tiles == 9 ? .k3 : .k2)
        }
    }
    var title: String {
        switch self {
        case .pass: return tr("直通", "Passthrough")
        case .single: return tr("快速", "Fast")
        case .tiled: return tr("均衡", "Balanced")
        case .tiledMid: return tr("清晰", "Sharp")
        case .tiledHigh: return tr("画质", "Quality")
        }
    }
}

// MARK: - Background sample collector (non-blocking ring buffer + async raw NV12 dump)

final class SampleCollector {
    enum Kind: String, CaseIterable {
        case occlusion = "occlusion"      // centre character steady while surrounding background moves fast
        case fastPan = "fast_pan"         // sustained whole-screen rapid camera whip
        case sceneCut = "scene_cut"       // abrupt camera/UI cut between two frames
        case stutterGap = "stutter_gap"   // game itself dropped frames (46-90 ms gap) during motion
    }
    private struct SlotMeta: Codable {
        var seq: Int
        var ptsSec: Double
        var gapMs: Double
        var mode: Int
        var allDiff: Double
        var centerDiff: Double
        var outerDiff: Double
        var meanY: Double
        var texGrad: Double
    }
    private struct ClipMeta: Codable {
        var kind: String
        var createdBeijing: String
        var width: Int
        var height: Int
        var pixelFormat: String
        var frameBytes: Int
        var frameCount: Int
        var triggerFrameOffset: Int
        var frames: [SlotMeta]
    }

    private let ringCap = 34
    private let perSessionAutoLimit = 4
    private let onDiskAutoCap = 8
    private let manualSessionLimit = 12
    private let ringQueue = DispatchQueue(label: "collector.ring", qos: .userInitiated)
    private let diskQueue = DispatchQueue(label: "collector.disk", qos: .utility)
    private let previewCtx = CIContext(options: [.useSoftwareRenderer: false])
    private let stateLock = NSLock()
    private var copyInFlight = false
    private var savedTotal = 0

    // Owned exclusively by ringQueue:
    private var ringW = 0, ringH = 0, frameBytes = 0
    private var pixFmt = "420v"
    private var slots: [Data] = []
    private var metas: [SlotMeta] = []
    private var head = 0, count = 0, seq = 0, warmupSeen = 0
    private var lastAutoSeq = -1000
    private var occStreak = 0
    private var prevAllDiff = 0.0
    private var sessionCounts: [Kind: Int] = [:]
    private var diskCounts: [Kind: Int] = [:]
    private var manualCount = 0
    private var pendingAuto: (kind: Kind, triggerSeq: Int, dueSeq: Int)?


    init() {
        guard opts.collect, !opts.list, !opts.selftest else { return }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: opts.sampleDir, withIntermediateDirectories: true)
        let items = (try? fm.contentsOfDirectory(atPath: opts.sampleDir)) ?? []
        var existingAuto = 0
        for k in Kind.allCases {
            let c = items.filter { $0.contains("_\(k.rawValue)_") }.count
            diskCounts[k] = c; existingAuto += c
        }
        stateLock.lock(); savedTotal = items.filter { $0.hasPrefix("20") }.count; stateLock.unlock()
        Log.shared.line("collector: on -> \(opts.sampleDir) (existing auto \(existingAuto), press S to save last 1 s)")
    }

    /// Non-blocking entry point from Pipeline.handle. At most one frame is ever held in flight (~0.15 ms copy).
    func observe(_ pb: CVPixelBuffer, pts: CMTime, gapMs: Double, mode: Mode) {
        guard opts.collect, CVPixelBufferGetPlaneCount(pb) == 2 else { return }
        let sub = CVPixelBufferGetPixelFormatType(pb)
        guard sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return }
        stateLock.lock()
        if copyInFlight { stateLock.unlock(); return }
        copyInFlight = true
        stateLock.unlock()
        let ptsSec = CMTimeGetSeconds(pts), fmtStr = fourCC(sub), modeRaw = mode.rawValue
        ringQueue.async {
            self.ingest(pb, ptsSec: ptsSec, gapMs: gapMs, fmtStr: fmtStr, modeRaw: modeRaw)
        }
    }

    private func ingest(_ pb: CVPixelBuffer, ptsSec: Double, gapMs: Double, fmtStr: String, modeRaw: Int) {
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        guard w >= 64, h >= 64, w % 2 == 0, h % 2 == 0 else {
            stateLock.lock(); copyInFlight = false; stateLock.unlock(); return
        }
        let needBytes = w * h + w * (h / 2)
        if w != ringW || h != ringH || needBytes != frameBytes {
            ringW = w; ringH = h; frameBytes = needBytes; pixFmt = fmtStr
            slots = (0..<ringCap).map { _ in Data(count: needBytes) }
            metas = Array(repeating: SlotMeta(seq: 0, ptsSec: 0, gapMs: 0, mode: 0, allDiff: 0, centerDiff: 0, outerDiff: 0, meanY: 0, texGrad: 0), count: ringCap)
            head = 0; count = 0; warmupSeen = 0; pendingAuto = nil; occStreak = 0; prevAllDiff = 0
        }
        let slotIdx = head
        // Copy both NV12 planes tightly and unlock/release the capture buffer immediately.
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        if let ySrc = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
           let uvSrc = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            slots[slotIdx].withUnsafeMutableBytes { dstRaw in
                guard let dst = dstRaw.baseAddress else { return }
                for r in 0..<h { memcpy(dst + r * w, ySrc + r * yBpr, w) }
                let uvDst = dst + w * h
                for r in 0..<(h / 2) { memcpy(uvDst + r * w, uvSrc + r * uvBpr, w) }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        stateLock.lock(); copyInFlight = false; stateLock.unlock()

        // Sparse regional luma analysis on our private copy (zero contention with capture/GPU).
        seq += 1; warmupSeen += 1
        var allDiff = 0.0, centerDiff = 0.0, outerDiff = 0.0, meanY = 0.0, texGrad = 0.0
        if count > 0 {
            let prevIdx = (head - 1 + ringCap) % ringCap
            slots[slotIdx].withUnsafeBytes { curRaw in
                slots[prevIdx].withUnsafeBytes { prevRaw in
                    let cur = curRaw.bindMemory(to: UInt8.self).baseAddress!
                    let prv = prevRaw.bindMemory(to: UInt8.self).baseAddress!
                    let cx0 = w * 35 / 100, cx1 = w * 65 / 100
                    let cy0 = h * 22 / 100, cy1 = h * 85 / 100
                    let hudX = w * 22 / 100, hudY = h * 75 / 100, subY = h * 88 / 100
                    var sumAll = 0, nAll = 0, sumCen = 0, nCen = 0, sumOut = 0, nOut = 0
                    var sumY = 0, sumGrad = 0
                    var y = 12
                    while y < h - 12 {
                        let row = y * w
                        var x = 12
                        while x < w - 16 {
                            let c = Int(cur[row + x]), p = Int(prv[row + x])
                            let d = abs(c - p)
                            sumAll += d; nAll += 1
                            sumY += c; sumGrad += abs(c - Int(cur[row + x + 4]))
                            if x >= cx0 && x < cx1 && y >= cy0 && y < cy1 {
                                sumCen += d; nCen += 1
                            } else if !(x < hudX && y > hudY) && y < subY {
                                sumOut += d; nOut += 1
                            }
                            x += 24
                        }
                        y += 24
                    }
                    if nAll > 0 {
                        allDiff = Double(sumAll) / Double(nAll)
                        meanY = Double(sumY) / Double(nAll)
                        texGrad = Double(sumGrad) / Double(nAll)
                    }
                    if nCen > 0 { centerDiff = Double(sumCen) / Double(nCen) }
                    if nOut > 0 { outerDiff = Double(sumOut) / Double(nOut) }
                }
            }
        }
        metas[slotIdx] = SlotMeta(seq: seq, ptsSec: ptsSec, gapMs: gapMs, mode: modeRaw,
                                  allDiff: allDiff, centerDiff: centerDiff, outerDiff: outerDiff,
                                  meanY: meanY, texGrad: texGrad)
        head = (head + 1) % ringCap
        if count < ringCap { count += 1 }

        // Fulfill any pending auto-capture once 2 post-event frames have arrived.
        if let pend = pendingAuto, seq >= pend.dueSeq {
            pendingAuto = nil
            flushWindow(kind: pend.kind.rawValue, maxFrames: 6, triggerSeq: pend.triggerSeq, notify: nil)
        } else if pendingAuto == nil, warmupSeen > 150, count >= 6, seq - lastAutoSeq >= 240, meanY >= 12.0, texGrad >= 1.5 {
            if outerDiff >= 10.0 && outerDiff >= centerDiff * 2.0 && centerDiff <= 9.0 && allDiff < 42.0 {
                occStreak += 1
            } else {
                occStreak = 0
            }
            var hit: Kind? = nil
            if canAuto(.sceneCut), allDiff >= 42.0, prevAllDiff < 20.0 {
                hit = .sceneCut
            } else if canAuto(.stutterGap), gapMs >= 46.0, gapMs <= 95.0, allDiff >= 6.0 {
                hit = .stutterGap
            } else if canAuto(.occlusion), occStreak >= 2 {
                hit = .occlusion; occStreak = 0
            } else if canAuto(.fastPan), allDiff >= 20.0, allDiff < 42.0, prevAllDiff >= 12.0 {
                hit = .fastPan
            }
            if let k = hit {
                sessionCounts[k, default: 0] += 1
                diskCounts[k, default: 0] += 1
                lastAutoSeq = seq
                pendingAuto = (k, seq, seq + 2)
            }
        }
        prevAllDiff = allDiff
    }

    private func canAuto(_ k: Kind) -> Bool {
        (sessionCounts[k] ?? 0) < perSessionAutoLimit && (diskCounts[k] ?? 0) < onDiskAutoCap
    }

    /// Key S: snapshot the last ~1 s (up to 30 frames) immediately without stalling gameplay.
    func saveManual(notify: @escaping (String) -> Void) {
        guard opts.collect else { DispatchQueue.main.async { notify(tr("画面保存已关闭（--no-collect）", "Saving is off (--no-collect)")) }; return }
        ringQueue.async {
            guard self.count >= 2, self.frameBytes > 0 else {
                DispatchQueue.main.async { notify(tr("还没有可保存的画面", "Nothing to save yet")) }; return
            }
            guard self.manualCount < self.manualSessionLimit else {
                DispatchQueue.main.async { notify(tr("本次最多保存 %d 次", "Limit reached: %d saves", self.manualSessionLimit)) }; return
            }
            self.manualCount += 1
            let idx = self.manualCount
            self.flushWindow(kind: String(format: "manual_%02d", idx), maxFrames: min(30, self.count), triggerSeq: self.seq, notify: notify)
        }
    }

    private func flushWindow(kind: String, maxFrames: Int, triggerSeq: Int, notify: ((String) -> Void)?) {
        let take = min(maxFrames, count)
        guard take >= 2 else { return }
        var copiedFrames: [Data] = []
        var copiedMetas: [SlotMeta] = []
        copiedFrames.reserveCapacity(take); copiedMetas.reserveCapacity(take)
        let start = (head - take + ringCap) % ringCap
        for i in 0..<take {
            let idx = (start + i) % ringCap
            copiedFrames.append(Data(slots[idx]))   // value copy on ringQueue (~2 ms for 6 frames, ~8 ms for 30)
            copiedMetas.append(metas[idx])
        }
        let w = ringW, h = ringH, fb = frameBytes, fmt = pixFmt
        let trigOffset = copiedMetas.firstIndex(where: { $0.seq == triggerSeq }) ?? (take - 1)
        diskQueue.async {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = TimeZone(identifier: "Asia/Shanghai")
            df.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = df.string(from: Date())
            self.stateLock.lock(); self.savedTotal += 1; let num = self.savedTotal; self.stateLock.unlock()
            let folderName = String(format: "%@_%@_%03d", stamp, kind, num)
            let dir = opts.sampleDir + "/" + folderName
            let fm = FileManager.default
            do {
                try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
                let nv12URL = URL(fileURLWithPath: dir + "/frames.nv12")
                fm.createFile(atPath: nv12URL.path, contents: nil)
                let fh = try FileHandle(forWritingTo: nv12URL)
                for d in copiedFrames { fh.write(d) }
                try fh.close()

                let clip = ClipMeta(kind: kind, createdBeijing: stamp, width: w, height: h,
                                    pixelFormat: fmt, frameBytes: fb, frameCount: take,
                                    triggerFrameOffset: trigOffset, frames: copiedMetas)
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                let json = try enc.encode(clip)
                try json.write(to: URL(fileURLWithPath: dir + "/meta.json"))

                self.writePreview(nv12: copiedFrames[trigOffset], width: w, height: h, fmt: fmt, to: dir + "/preview.jpg")
                let trigMeta = copiedMetas[trigOffset]
                Log.shared.line(String(format: "sample saved: %@ (%d frames, %dx%d, allDiff %.1f center %.1f outer %.1f gap %.1f ms)",
                                       folderName, take, w, h, trigMeta.allDiff, trigMeta.centerDiff, trigMeta.outerDiff, trigMeta.gapMs))
                if let notify {
                    DispatchQueue.main.async { notify(tr("已保存最近 1 秒（%d 帧）", "Saved the last second (%d frames)", take)) }
                }
            } catch {
                Log.shared.line("sample save failed: \(error.localizedDescription)")
                if let notify { DispatchQueue.main.async { notify(tr("保存失败：", "Save failed: ") + error.localizedDescription) } }
            }
        }
    }

    private func writePreview(nv12: Data, width: Int, height: Int, fmt: String, to path: String) {
        let ost: OSType = fmt == "420f" ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, ost, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &pb) == kCVReturnSuccess,
              let pb else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        nv12.withUnsafeBytes { srcRaw in
            guard let src = srcRaw.baseAddress else { return }
            if let yDst = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let uvDst = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), uvBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                for r in 0..<height { memcpy(yDst + r * yBpr, src + r * width, width) }
                let uvSrc = src + width * height
                for r in 0..<(height / 2) { memcpy(uvDst + r * uvBpr, uvSrc + r * width, width) }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        var ci = CIImage(cvPixelBuffer: pb)
        if width > 1280 {
            let s = 1280.0 / Double(width)
            ci = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        if let cs = CGColorSpace(name: CGColorSpace.sRGB) {
            try? previewCtx.writeJPEGRepresentation(of: ci, to: URL(fileURLWithPath: path), colorSpace: cs,
                                                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85])
        }
    }
}



// MARK: - Privileged UVC Bulk Helper Client (Shared IOSurface Ring)

@_silgen_name("bootstrap_register")
private func c_bootstrap_register(_ bp: mach_port_t, _ serviceName: UnsafePointer<CChar>, _ sp: mach_port_t) -> kern_return_t

@_silgen_name("bootstrap_look_up")
private func c_bootstrap_look_up(_ bp: mach_port_t, _ serviceName: UnsafePointer<CChar>, _ sp: UnsafeMutablePointer<mach_port_t>) -> kern_return_t

/// Ties the kernel IOSurface use count to a CVPixelBuffer's lifetime so the helper never overwrites
/// a ring slot while the CPU, the interpolation engine, SampleCollector, or the display layer still holds the frame.
private final class SurfaceLease {
    let surface: IOSurfaceRef
    init(_ surface: IOSurfaceRef) {
        self.surface = surface
        IOSurfaceIncrementUseCount(surface)
    }
    deinit {
        IOSurfaceDecrementUseCount(surface)
    }
}

final class RawUVCCapture {
    static let installedHelperPath = "/usr/local/libexec/macap-uvc-helper"
    static let ringSlots = 8
    private static let helloMagic: UInt32 = 0x55564348 // "UVCH"
    private static let helloFlagAudio: UInt32 = 0x00010000
    private static let readyMagic: UInt32 = 0x55565244 // "UVRD"
    static let readyFlagHelperAudio = 0x00000100
    static let readyFlagCapturedDevice = 0x00000200
    private static let frameMagic: UInt32 = 0x55564652 // "UVFR"
    private static let audioMagic: UInt32 = 0x55564155 // "UVAU"
    private static let portMsgID: mach_msg_id_t = 0x55565054 // "UVPT"
    private static let leaseKey: CFString = "local.macap.surface.lease" as CFString

    private struct RecvPortsMsg {
        var hdr: mach_msg_header_t
        var body: mach_msg_body_t
        var p0: mach_msg_port_descriptor_t
        var p1: mach_msg_port_descriptor_t
        var p2: mach_msg_port_descriptor_t
        var p3: mach_msg_port_descriptor_t
        var p4: mach_msg_port_descriptor_t
        var p5: mach_msg_port_descriptor_t
        var p6: mach_msg_port_descriptor_t
        var p7: mach_msg_port_descriptor_t
        var trailer: mach_msg_trailer_t
    }

    private struct SendPortsMsg {
        var hdr: mach_msg_header_t
        var body: mach_msg_body_t
        var p0: mach_msg_port_descriptor_t
        var p1: mach_msg_port_descriptor_t
        var p2: mach_msg_port_descriptor_t
        var p3: mach_msg_port_descriptor_t
        var p4: mach_msg_port_descriptor_t
        var p5: mach_msg_port_descriptor_t
        var p6: mach_msg_port_descriptor_t
        var p7: mach_msg_port_descriptor_t
    }

    private let stateLock = NSLock()
    private var stopping = false
    private var proc: Process?
    private var inWriteFD: Int32 = -1
    private var pipeIn: Pipe?
    private var watchdog: DispatchSourceTimer?
    private var lastFrameMonoNs: UInt64 = 0

    var onFrame: ((CVPixelBuffer, CMTime, CMTime) -> Void)?
    var onAudio: ((Data) -> Void)?
    var onUnexpectedExit: (() -> Void)?

    /// Verifies that the helper binary and every ancestor directory are root-owned, non-symlink,
    /// and neither group-writable nor world-writable before invoking sudo -n.
    static func verifyHelperBinary(_ path: String) -> (ok: Bool, reason: String) {
        guard path.hasPrefix("/") else { return (false, "helper path must be absolute") }
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return (false, "empty helper path") }
        var cur = ""
        for (idx, part) in parts.enumerated() {
            cur += "/" + part
            var st = stat()
            if lstat(cur, &st) != 0 {
                return (false, "missing \(cur)")
            }
            let ftype = st.st_mode & S_IFMT
            if ftype == S_IFLNK {
                return (false, "refusing symlink \(cur)")
            }
            let isLast = (idx == parts.count - 1)
            if isLast {
                if ftype != S_IFREG { return (false, "not a regular file: \(cur)") }
                if (st.st_mode & 0o111) == 0 { return (false, "not executable: \(cur)") }
            } else {
                if ftype != S_IFDIR { return (false, "not a directory: \(cur)") }
            }
            if st.st_uid != 0 {
                return (false, "\(cur) not owned by root (uid=\(st.st_uid))")
            }
            if (st.st_mode & 0o022) != 0 {
                return (false, "\(cur) is group/world writable")
            }
        }
        return (true, "ok")
    }

    static func desiredModeName(maxWidth: Int, fps: Double) -> String {
        if maxWidth > 0 && maxWidth < 2560 { return "1080p60" }
        if maxWidth > 0 && maxWidth < 3840 { return "2k60" }
        return fps < 45 ? "4k30" : "4k60"
    }

    /// Best-effort software release of USB capture state if a prior helper died on SIGKILL.
    static func runRecoverIfInstalled() {
        guard verifyHelperBinary(installedHelperPath).ok else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", installedHelperPath, "--recover"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let deadline = Date().addingTimeInterval(2.0)
            while p.isRunning && Date() < deadline { usleep(40_000) }
            if p.isRunning { p.terminate() }
        } catch {}
    }

    private static func writeFull(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
        var off = 0
        while off < count {
            let n = Darwin.write(fd, bytes.advanced(by: off), count - off)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            off += n
        }
        return true
    }

    private static func readFull(_ fd: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Bool {
        var off = 0
        while off < count {
            let n = Darwin.read(fd, bytes.advanced(by: off), count - off)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            off += n
        }
        return true
    }

    private static func pollReadable(_ fd: Int32, timeoutMs: Int32) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let r = Darwin.poll(&pfd, 1, timeoutMs)
            if r < 0 && errno == EINTR { continue }
            return r > 0 && (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0
        }
    }

    private static func readNonBlockingString(_ fd: Int32) -> String {
        guard pollReadable(fd, timeoutMs: 20) else { return "" }
        var buf = [UInt8](repeating: 0, count: 512)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else { return "" }
        return String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func packHello(clientPid: UInt32, ringSlots: UInt32, nonce: UInt64, wantAudio: Bool) -> Data {
        var d = Data(capacity: 24)
        var m = helloMagic.littleEndian; withUnsafeBytes(of: &m) { d.append(contentsOf: $0) }
        let verBits: UInt32 = 1 | (wantAudio ? helloFlagAudio : 0)
        var v = verBits.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) }
        var p = clientPid.littleEndian; withUnsafeBytes(of: &p) { d.append(contentsOf: $0) }
        var r = ringSlots.littleEndian; withUnsafeBytes(of: &r) { d.append(contentsOf: $0) }
        var n = nonce.littleEndian; withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
        return d
    }

    func start(modeName: String, wantAudio: Bool) -> (ok: Bool, width: Int, height: Int, usbSpeed: Int, reason: String) {
        signal(SIGPIPE, SIG_IGN)
        let check = Self.verifyHelperBinary(Self.installedHelperPath)
        guard check.ok else {
            return (false, 0, 0, 0, "\(check.reason) (run sudo ./tools/install_uvc_helper.sh)")
        }

        let pIn = Pipe(), pOut = Pipe(), pErr = Pipe()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", Self.installedHelperPath, "--mode", modeName]
        p.standardInput = pIn
        p.standardOutput = pOut
        p.standardError = pErr

        let tLaunch = CACurrentMediaTime()
        do {
            try p.run()
        } catch {
            return (false, 0, 0, 0, "sudo launch failed: \(error.localizedDescription)")
        }

        let res = handshakeAndStartLoop(
            writeFD: pIn.fileHandleForWriting.fileDescriptor,
            readFD: pOut.fileHandleForReading.fileDescriptor,
            errHandle: pErr.fileHandleForReading,
            process: p,
            pipes: (pIn, pOut, pErr),
            wantAudio: wantAudio
        )
        if !res.ok {
            try? pIn.fileHandleForWriting.close()
            try? pOut.fileHandleForReading.close()
            try? pErr.fileHandleForReading.close()
            if p.isRunning { p.terminate() }
            let deadline = Date().addingTimeInterval(1.2)
            while p.isRunning && Date() < deadline { usleep(20_000) }
            // If helper ran long enough to touch USB before failing, let DriverKit settle before AVFoundation fallback
            if CACurrentMediaTime() - tLaunch > 0.15 { usleep(800_000) }
        }
        return res
    }

    fileprivate func handshakeAndStartLoop(
        writeFD: Int32,
        readFD: Int32,
        errHandle: FileHandle?,
        process: Process?,
        pipes: (Pipe, Pipe, Pipe)?,
        wantAudio: Bool = false
    ) -> (ok: Bool, width: Int, height: Int, usbSpeed: Int, reason: String) {
        signal(SIGPIPE, SIG_IGN)
        var bp: mach_port_t = 0
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bp) == KERN_SUCCESS else {
            return (false, 0, 0, 0, "bootstrap port unavailable")
        }
        var srvPort: mach_port_t = 0
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &srvPort) == KERN_SUCCESS else {
            return (false, 0, 0, 0, "mach_port_allocate failed")
        }
        _ = mach_port_insert_right(mach_task_self_, srvPort, srvPort, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND))
        defer {
            mach_port_deallocate(mach_task_self_, srvPort)
            mach_port_mod_refs(mach_task_self_, srvPort, MACH_PORT_RIGHT_RECEIVE, -1)
        }

        let nonce = UInt64.random(in: 1...UInt64.max)
        let svcName = String(format: "local.macap.uvc.%u.%016llx", UInt32(getpid()), nonce)
        let regKr = svcName.withCString { c_bootstrap_register(bp, $0, srvPort) }
        guard regKr == KERN_SUCCESS else {
            return (false, 0, 0, 0, String(format: "bootstrap_register failed (0x%x)", regKr))
        }

        let errFD = errHandle?.fileDescriptor ?? -1
        let hello = Self.packHello(clientPid: UInt32(getpid()), ringSlots: UInt32(Self.ringSlots), nonce: nonce, wantAudio: wantAudio)
        let wroteHello = hello.withUnsafeBytes { raw in
            Self.writeFull(writeFD, raw.baseAddress!, raw.count)
        }
        guard wroteHello else {
            let errText = errFD >= 0 ? Self.readNonBlockingString(errFD) : ""
            return (false, 0, 0, 0, errText.isEmpty ? "helper handshake write failed (sudo NOPASSWD not configured?)" : errText)
        }

        var rmsg = RecvPortsMsg(
            hdr: mach_msg_header_t(), body: mach_msg_body_t(),
            p0: mach_msg_port_descriptor_t(), p1: mach_msg_port_descriptor_t(),
            p2: mach_msg_port_descriptor_t(), p3: mach_msg_port_descriptor_t(),
            p4: mach_msg_port_descriptor_t(), p5: mach_msg_port_descriptor_t(),
            p6: mach_msg_port_descriptor_t(), p7: mach_msg_port_descriptor_t(),
            trailer: mach_msg_trailer_t()
        )
        // Poll Mach receive in 100 ms steps so an immediate sudo/helper exit returns in <150 ms instead of 3.5 s.
        var rcvKr: kern_return_t = MACH_RCV_TIMED_OUT
        for _ in 0..<35 {
            rcvKr = withUnsafeMutablePointer(to: &rmsg) { ptr -> kern_return_t in
                ptr.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) { hdrPtr in
                    mach_msg(hdrPtr, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                             mach_msg_size_t(MemoryLayout<RecvPortsMsg>.size), srvPort, 100, mach_port_t(MACH_PORT_NULL))
                }
            }
            if rcvKr == KERN_SUCCESS { break }
            if let p = process, !p.isRunning { break }
        }
        guard rcvKr == KERN_SUCCESS, rmsg.hdr.msgh_id == Self.portMsgID, rmsg.body.msgh_descriptor_count == UInt32(Self.ringSlots) else {
            let errText = errFD >= 0 ? Self.readNonBlockingString(errFD) : ""
            return (false, 0, 0, 0, errText.isEmpty ? String(format: "helper port recv failed (0x%x)", rcvKr) : errText)
        }

        let portList = [rmsg.p0.name, rmsg.p1.name, rmsg.p2.name, rmsg.p3.name, rmsg.p4.name, rmsg.p5.name, rmsg.p6.name, rmsg.p7.name]
        var surfaces: [IOSurfaceRef] = []
        surfaces.reserveCapacity(Self.ringSlots)
        for mp in portList {
            if let s = IOSurfaceLookupFromMachPort(mp) {
                surfaces.append(s)
            }
            mach_port_deallocate(mach_task_self_, mp)
        }
        guard surfaces.count == Self.ringSlots else {
            return (false, 0, 0, 0, "IOSurfaceLookupFromMachPort incomplete (\(surfaces.count)/\(Self.ringSlots))")
        }

        guard Self.pollReadable(readFD, timeoutMs: 1500) else {
            return (false, 0, 0, 0, "helper ready packet timed out")
        }
        var readyBuf = [UInt32](repeating: 0, count: 6)
        let gotReady = readyBuf.withUnsafeMutableBytes { raw in
            Self.readFull(readFD, raw.baseAddress!, raw.count)
        }
        guard gotReady, UInt32(littleEndian: readyBuf[0]) == Self.readyMagic else {
            return (false, 0, 0, 0, "helper ready packet invalid")
        }
        let width = Int(UInt32(littleEndian: readyBuf[1]))
        let height = Int(UInt32(littleEndian: readyBuf[2]))
        let usbSpeed = Int(UInt32(littleEndian: readyBuf[5]))

        let ownedOut = pipes?.1
        let ownedErr = pipes?.2

        stateLock.lock()
        stopping = false
        proc = process
        pipeIn = pipes?.0
        inWriteFD = writeFD
        lastFrameMonoNs = DispatchTime.now().uptimeNanoseconds
        stateLock.unlock()

        // No-frame watchdog: if the helper stays alive without delivering any frame for >3.0 s, trigger recovery.
        if process != nil {
            let wd = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            wd.schedule(deadline: .now() + 1.0, repeating: 1.0)
            wd.setEventHandler { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let isStopping = self.stopping
                let lastNs = self.lastFrameMonoNs
                self.stateLock.unlock()
                guard !isStopping else { return }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs > lastNs && (nowNs - lastNs) > 3_000_000_000 {
                    Log.shared.line("raw-usb watchdog: no frames for >3.0 s; triggering recovery")
                    self.stop()
                    self.onUnexpectedExit?()
                }
            }
            stateLock.lock()
            watchdog = wd
            stateLock.unlock()
            wd.resume()
        }

        // Close stderr read end once handshake succeeds so helper stderr writes get EPIPE (SIGPIPE ignored)
        // instead of ever filling a 64 KB pipe buffer during multi-hour sessions.
        try? ownedErr?.fileHandleForReading.close()

        let reader = Thread { [weak self] in
            defer {
                try? ownedOut?.fileHandleForReading.close()
            }
            var hdrBuf = [UInt32](repeating: 0, count: 2)  // 8 bytes: magic(u32), slot_or_len(u32)
            var bodyBuf = [UInt64](repeating: 0, count: 3) // 24 bytes for frameMagic: seq, pts_mach, arrival_mach
            while true {
                var keepGoing = false
                autoreleasepool {
                    let okHdr = hdrBuf.withUnsafeMutableBytes { raw in
                        Self.readFull(readFD, raw.baseAddress!, raw.count)
                    }
                    guard okHdr, let self else { return }
                    let magic = UInt32(littleEndian: hdrBuf[0])
                    let arg = UInt32(littleEndian: hdrBuf[1])

                    if magic == Self.frameMagic {
                        let slot = Int(arg)
                        guard slot >= 0, slot < surfaces.count else { return }
                        let okBody = bodyBuf.withUnsafeMutableBytes { raw in
                            Self.readFull(readFD, raw.baseAddress!, raw.count)
                        }
                        guard okBody else { return }
                        let ptsMach = UInt64(littleEndian: bodyBuf[1])

                        self.stateLock.lock()
                        if self.stopping {
                            self.stateLock.unlock()
                            return
                        }
                        self.lastFrameMonoNs = DispatchTime.now().uptimeNanoseconds
                        self.stateLock.unlock()
                        keepGoing = true

                        let surf = surfaces[slot]
                        var umPB: Unmanaged<CVPixelBuffer>?
                        let cvr = CVPixelBufferCreateWithIOSurface(nil, surf, nil, &umPB)
                        var wrapped: CVPixelBuffer?
                        if cvr == kCVReturnSuccess, let umPB {
                            let pb = umPB.takeRetainedValue()
                            // Match UVC Color Matching descriptor (bColorPrimaries=1, bTransferCharacteristics=1,
                            // bMatrixCoefficients=1 = Rec.709, 4:2:0 Left siting) so VideoToolbox uses BT.709 YCbCr->RGB
                            // instead of defaulting to BT.601, and wide-gamut displays color-manage accurately.
                            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
                            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                            CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Left, .shouldPropagate)
                            CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey, kCVImageBufferChromaLocation_Left, .shouldPropagate)
                            // Increment IOSurface kernel use count BEFORE acknowledging slot back to helper.
                            // Use .shouldNotPropagate so copyColor never propagates the raw slot lease onto mid-frames!
                            CVBufferSetAttachment(pb, Self.leaseKey, SurfaceLease(surf), .shouldNotPropagate)
                            wrapped = pb
                        }

                        // Send 1-byte ack under stateLock so stop() cannot close writeFD concurrently.
                        self.stateLock.lock()
                        let activeWFD = self.stopping ? -1 : self.inWriteFD
                        if activeWFD >= 0 {
                            var ack = UInt8(slot)
                            _ = withUnsafeBytes(of: &ack) { Self.writeFull(activeWFD, $0.baseAddress!, 1) }
                        }
                        let deliverNow = !self.stopping
                        self.stateLock.unlock()

                        if deliverNow, let pb = wrapped {
                            wrapped = nil
                            let arrival = hostNow()
                            let pts = CMClockMakeHostTimeFromSystemUnits(ptsMach)
                            self.onFrame?(pb, pts, arrival)
                        }
                    } else if magic == Self.audioMagic {
                        let byteLen = Int(arg)
                        guard byteLen > 0, byteLen <= 16_384, (byteLen & 3) == 0 else { return }
                        var pcm = Data(count: byteLen)
                        let okPCM = pcm.withUnsafeMutableBytes { raw in
                            Self.readFull(readFD, raw.baseAddress!, byteLen)
                        }
                        guard okPCM else { return }
                        self.stateLock.lock()
                        let deliverNow = !self.stopping
                        self.stateLock.unlock()
                        guard deliverNow else { return }
                        keepGoing = true
                        self.onAudio?(pcm)
                    } else {
                        return
                    }
                }
                if !keepGoing { break }
            }
            guard let self else { return }
            self.stateLock.lock()
            let wasStopping = self.stopping
            let wd = self.watchdog
            self.watchdog = nil
            self.stateLock.unlock()
            wd?.cancel()
            if !wasStopping {
                self.onUnexpectedExit?()
            }
        }
        reader.name = "capture.rawusb.reader"
        reader.qualityOfService = .userInteractive
        reader.start()

        return (true, width, height, usbSpeed, "ok")
    }

    func stop() {
        stateLock.lock()
        if stopping { stateLock.unlock(); return }
        stopping = true
        let wfd = inWriteFD
        let p = proc
        let pin = pipeIn
        let wd = watchdog
        inWriteFD = -1
        proc = nil
        pipeIn = nil
        watchdog = nil
        if wfd >= 0 {
            var quitByte: UInt8 = 0xFF
            _ = withUnsafeBytes(of: &quitByte) { Self.writeFull(wfd, $0.baseAddress!, 1) }
        }
        try? pin?.fileHandleForWriting.close()
        stateLock.unlock()

        wd?.cancel()
        if let p {
            let deadline = Date().addingTimeInterval(1.2)
            while p.isRunning && Date() < deadline { usleep(20_000) }
        }
    }

    /// Deterministic offline self-test (--selftest): validates helper ownership checks, Mach IOSurface
    /// ring handoff, SurfaceLease kernel use-count lifecycle, pixel integrity, and timestamp conversion.
    static func runSelfTest() -> Bool {
        // 1. Ownership & symlink gate checks
        if verifyHelperBinary("relative/path").ok {
            fputs("SELFTEST FAIL: accepted relative path\n", stderr); return false
        }
        if !verifyHelperBinary("/usr/bin/true").ok {
            fputs("SELFTEST FAIL: rejected root-owned /usr/bin/true\n", stderr); return false
        }
        let tmpDir = NSTemporaryDirectory() + "ci_selftest_\(getpid())"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: tmpDir) }
        let userFile = tmpDir + "/fake_helper"
        fm.createFile(atPath: userFile, contents: Data([0xCF]), attributes: [.posixPermissions: 0o755])
        if verifyHelperBinary(userFile).ok {
            fputs("SELFTEST FAIL: accepted non-root user-owned file\n", stderr); return false
        }
        let symPath = tmpDir + "/sym_true"
        try? fm.createSymbolicLink(atPath: symPath, withDestinationPath: "/usr/bin/true")
        if verifyHelperBinary(symPath).ok {
            fputs("SELFTEST FAIL: accepted symlink\n", stderr); return false
        }

        // 2. Full in-process mock helper <-> RawUVCCapture Mach port + pipe handshake & frame lease check
        let c2h = Pipe(), h2c = Pipe()
        let w = 128, h = 72
        var helperSurfs: [IOSurfaceRef] = []
        for _ in 0..<ringSlots {
            let p0: [CFString: Any] = [
                kIOSurfacePlaneWidth: w, kIOSurfacePlaneHeight: h,
                kIOSurfacePlaneBytesPerElement: 1, kIOSurfacePlaneBytesPerRow: w,
                kIOSurfacePlaneSize: w * h, kIOSurfacePlaneOffset: 0
            ]
            let p1: [CFString: Any] = [
                kIOSurfacePlaneWidth: w / 2, kIOSurfacePlaneHeight: h / 2,
                kIOSurfacePlaneBytesPerElement: 2, kIOSurfacePlaneBytesPerRow: w,
                kIOSurfacePlaneSize: w * (h / 2), kIOSurfacePlaneOffset: w * h
            ]
            let props: [CFString: Any] = [
                kIOSurfaceWidth: w, kIOSurfaceHeight: h,
                kIOSurfacePixelFormat: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                kIOSurfaceAllocSize: w * h * 3 / 2,
                kIOSurfacePlaneInfo: [p0, p1]
            ]
            guard let s = IOSurfaceCreate(props as CFDictionary) else {
                fputs("SELFTEST FAIL: IOSurfaceCreate failed\n", stderr); return false
            }
            helperSurfs.append(s)
        }

        // Paint deterministic marker into slot 3
        IOSurfaceLock(helperSurfs[3], [], nil)
        let baseY = IOSurfaceGetBaseAddressOfPlane(helperSurfs[3], 0)
        memset(baseY, 0x5A, w * h)
        IOSurfaceUnlock(helperSurfs[3], [], nil)

        var ackReceived: UInt8 = 0xEE
        let ackSem = DispatchSemaphore(value: 0)
        let hReadFD = c2h.fileHandleForReading.fileDescriptor
        let hWriteFD = h2c.fileHandleForWriting.fileDescriptor

        let mockHelper = Thread {
            var hello = [UInt8](repeating: 0, count: 24)
            guard readFull(hReadFD, &hello, 24) else { return }
            let pid = hello.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 8, as: UInt32.self)) }
            let nonce = hello.withUnsafeBytes { UInt64(littleEndian: $0.load(fromByteOffset: 16, as: UInt64.self)) }

            var bp: mach_port_t = 0
            _ = task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bp)
            let svc = String(format: "local.macap.uvc.%u.%016llx", pid, nonce)
            var dst: mach_port_t = 0
            guard svc.withCString({ c_bootstrap_look_up(bp, $0, &dst) }) == KERN_SUCCESS else { return }

            func desc(_ s: IOSurfaceRef) -> mach_msg_port_descriptor_t {
                var d = mach_msg_port_descriptor_t()
                d.name = IOSurfaceCreateMachPort(s)
                d.disposition = mach_msg_type_name_t(MACH_MSG_TYPE_MOVE_SEND)
                d.type = mach_msg_descriptor_type_t(MACH_MSG_PORT_DESCRIPTOR)
                return d
            }
            var smsg = SendPortsMsg(
                hdr: mach_msg_header_t(), body: mach_msg_body_t(msgh_descriptor_count: UInt32(ringSlots)),
                p0: desc(helperSurfs[0]), p1: desc(helperSurfs[1]), p2: desc(helperSurfs[2]), p3: desc(helperSurfs[3]),
                p4: desc(helperSurfs[4]), p5: desc(helperSurfs[5]), p6: desc(helperSurfs[6]), p7: desc(helperSurfs[7])
            )
            let bits = UInt32(MACH_MSGH_BITS_COMPLEX) | UInt32(MACH_MSG_TYPE_MOVE_SEND)
            smsg.hdr.msgh_bits = bits
            smsg.hdr.msgh_size = mach_msg_size_t(MemoryLayout<SendPortsMsg>.size)
            smsg.hdr.msgh_remote_port = dst
            smsg.hdr.msgh_id = portMsgID
            _ = withUnsafeMutablePointer(to: &smsg) { ptr in
                ptr.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) { hdrPtr in
                    mach_msg(hdrPtr, MACH_SEND_MSG, mach_msg_size_t(MemoryLayout<SendPortsMsg>.size), 0, mach_port_t(MACH_PORT_NULL), 1000, mach_port_t(MACH_PORT_NULL))
                }
            }

            let readySpeed = UInt32(5 | readyFlagHelperAudio | readyFlagCapturedDevice)
            var ready: [UInt32] = [readyMagic.littleEndian, UInt32(w).littleEndian, UInt32(h).littleEndian,
                                   UInt32(0x34323076).littleEndian, UInt32(ringSlots).littleEndian, readySpeed.littleEndian]
            _ = ready.withUnsafeBytes { writeFull(hWriteFD, $0.baseAddress!, $0.count) }

            // Emit 16-byte UAC stereo S16LE packet before the video frame
            var ahdr: [UInt32] = [audioMagic.littleEndian, UInt32(16).littleEndian]
            var apcm: [UInt8] = Array(0..<16)
            _ = ahdr.withUnsafeBytes { writeFull(hWriteFD, $0.baseAddress!, $0.count) }
            _ = apcm.withUnsafeBytes { writeFull(hWriteFD, $0.baseAddress!, $0.count) }

            // Emit 1 frame in slot 3 with 14.7 ms simulated delivery delta
            var tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            let arrMach = mach_absolute_time()
            let deltaMach = UInt64(14_700_000) * UInt64(tb.denom) / UInt64(tb.numer)
            let ptsMach = arrMach - deltaMach
            let word0 = UInt64(frameMagic) | (UInt64(3) << 32)
            var fpkt: [UInt64] = [word0.littleEndian, UInt64(1).littleEndian, ptsMach.littleEndian, arrMach.littleEndian]
            _ = fpkt.withUnsafeBytes { writeFull(hWriteFD, $0.baseAddress!, $0.count) }

            var ack: UInt8 = 0
            if readFull(hReadFD, &ack, 1) {
                ackReceived = ack
                ackSem.signal()
            }
            var quit: UInt8 = 0
            _ = readFull(hReadFD, &quit, 1)
            try? h2c.fileHandleForWriting.close()
        }
        mockHelper.start()

        let cap = RawUVCCapture()
        var heldPB: CVPixelBuffer?
        var measuredDelivMs = -1.0
        var receivedAudio = Data()
        let frameSem = DispatchSemaphore(value: 0)
        let audioSem = DispatchSemaphore(value: 0)
        cap.onAudio = { pcm in
            receivedAudio = pcm
            audioSem.signal()
        }
        cap.onFrame = { pb, pts, arrival in
            heldPB = pb
            measuredDelivMs = ms(CMTimeSubtract(arrival, pts))
            frameSem.signal()
        }
        let hs = cap.handshakeAndStartLoop(
            writeFD: c2h.fileHandleForWriting.fileDescriptor,
            readFD: h2c.fileHandleForReading.fileDescriptor,
            errHandle: nil, process: nil, pipes: (c2h, h2c, Pipe()),
            wantAudio: true
        )
        guard hs.ok, hs.width == w, hs.height == h,
              (hs.usbSpeed & readyFlagHelperAudio) != 0 else {
            fputs("SELFTEST FAIL: handshake failed: \(hs.reason)\n", stderr); return false
        }
        guard audioSem.wait(timeout: .now() + 2.0) == .success,
              receivedAudio == Data(0..<16),
              frameSem.wait(timeout: .now() + 2.0) == .success,
              ackSem.wait(timeout: .now() + 2.0) == .success else {
            fputs("SELFTEST FAIL: audio, frame, or ack timeout\n", stderr); return false
        }
        var yByte: UInt8 = 0
        var inUseWhileHeld = false
        var derivedPB: CVPixelBuffer?
        autoreleasepool {
            if let pb = heldPB {
                inUseWhileHeld = IOSurfaceIsInUse(helperSurfs[3])
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                yByte = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self).pointee ?? 0
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                // Verify copyColor (.shouldPropagate) does NOT copy SurfaceLease (.shouldNotPropagate) onto derived frames!
                var tmpDerived: CVPixelBuffer?
                CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &tmpDerived)
                if let dst = tmpDerived {
                    copyColor(from: pb, to: dst)
                    derivedPB = dst
                }
            }
            heldPB = nil
        }
        // Verify ack was sent AFTER incrementing IOSurface kernel use count!
        if ackReceived != 3 || !inUseWhileHeld {
            fputs("SELFTEST FAIL: lease useCount not active while CVPixelBuffer held\n", stderr); return false
        }
        if let dst = derivedPB {
            let att = CVBufferCopyAttachments(dst, .shouldPropagate) as NSDictionary?
            if (att?[kCVImageBufferYCbCrMatrixKey] as? String) != (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
                fputs("SELFTEST FAIL: Rec.709 color attachments did not propagate\n", stderr); return false
            }
        }
        if yByte != 0x5A {
            fputs("SELFTEST FAIL: pixel mismatch (got 0x\(String(yByte, radix: 16)))\n", stderr); return false
        }
        if measuredDelivMs < 14.5 || measuredDelivMs > 30.0 {
            fputs("SELFTEST FAIL: unexpected deliveryMs=\(measuredDelivMs)\n", stderr); return false
        }
        // Even while derivedPB is still alive, helperSurfs[3] MUST become free!
        for _ in 0..<40 {
            if !IOSurfaceIsInUse(helperSurfs[3]) { break }
            usleep(5_000)
        }
        if IOSurfaceIsInUse(helperSurfs[3]) {
            fputs("SELFTEST FAIL: IOSurface still marked in-use after CVPixelBuffer release (propagated leak)\n", stderr); return false
        }
        _ = derivedPB
        cap.stop()

        // 3. Verify fast handshake abort (< 400 ms) when child process exits immediately (e.g. sudo -n denied)
        let fastIn = Pipe(), fastOut = Pipe(), fastErr = Pipe()
        let fastProc = Process()
        fastProc.executableURL = URL(fileURLWithPath: "/usr/bin/false")
        fastProc.standardInput = fastIn; fastProc.standardOutput = fastOut; fastProc.standardError = fastErr
        try? fastProc.run()
        fastProc.waitUntilExit()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let fastRes = RawUVCCapture().handshakeAndStartLoop(
            writeFD: fastIn.fileHandleForWriting.fileDescriptor,
            readFD: fastOut.fileHandleForReading.fileDescriptor,
            errHandle: fastErr.fileHandleForReading,
            process: fastProc,
            pipes: (fastIn, fastOut, fastErr)
        )
        let fastMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        try? fastIn.fileHandleForWriting.close()
        try? fastOut.fileHandleForReading.close()
        try? fastErr.fileHandleForReading.close()
        if fastRes.ok || fastMs > 400.0 {
            fputs("SELFTEST FAIL: dead-process handshake took \(fastMs) ms or succeeded\n", stderr); return false
        }

        // 4. Pure logic: version comparison for the update check, and the benchmark's mode pick.
        for (a, b, newer) in [("1.0.10", "1.0.9", true), ("1.0.5", "1.0.5", false), ("1.1", "1.0.9", true), ("1.0.4", "1.0.5", false), ("2.0", "1.9.9", true)]
            where UpdateCheck.isNewer(a, than: b) != newer {
            fputs("SELFTEST FAIL: isNewer(\(a), than: \(b)) should be \(newer)\n", stderr); return false
        }
        // Capture audio pick: a card whose audio input has a generic name (issue #6) and the Elgato.
        typealias AC = CaptureAudioMatch.Candidate
        let jyjsAudio = [AC(name: "OrayVirtualAudioDevice", modelID: "Oray", uniqueID: "oray", external: false),
                         AC(name: "HDMI", modelID: "JYJS UX535 4K144:1B80:E132", uniqueID: "AppleUSBAudioEngine:JYJS:JYJS UX535 4K144:1:3", external: false),
                         AC(name: "MacBook Pro麦克风", modelID: "Digital Mic", uniqueID: "BuiltInMicrophoneDevice", external: false)]
        let elgatoAudio = [AC(name: "MacBook Pro Microphone", modelID: "Digital Mic", uniqueID: "BuiltInMicrophoneDevice", external: false),
                           AC(name: "aaaa Microphone", modelID: "iPhone Mic", uniqueID: "D95E", external: false),
                           AC(name: "Elgato 4K X", modelID: "Elgato 4K X:0FD9:009C", uniqueID: "AppleUSBAudioEngine:Elgato:Elgato 4K X:A7:3", external: false)]
        let phoneOnly = [AC(name: "aaaa Microphone", modelID: "iPhone Mic", uniqueID: "D95E", external: true)]
        for (mode, name, model, list, want) in [
            ("auto", "JYJS UX535 4K144", "UVC Camera VendorID_7040 ProductID_57650", jyjsAudio, 1),   // USB id 1B80:E132
            ("auto", "JYJS UX535 4K144", "", jyjsAudio, 1),                                          // card name in the unique ID
            ("auto", "Elgato 4K X", "UVC Camera VendorID_4057 ProductID_156", elgatoAudio, 2),
            ("auto", "USB 3.2 Capture", "", phoneOnly, -1),
            ("HDMI", "", "", jyjsAudio, 1),
            ("", "Elgato 4K X", "", elgatoAudio, -1)] as [(String, String, String, [AC], Int)]
            where (CaptureAudioMatch.pick(mode: mode, videoName: name, videoModelID: model, candidates: list) ?? -1) != want {
            fputs("SELFTEST FAIL: capture audio pick(\(mode), \(name)) should be \(want)\n", stderr); return false
        }
        // Sound limiter: quiet sound gets exactly the boost, loud sound stays under the ceiling without being cut off,
        // and the way the card splits the sound into buffers makes no difference.
        func limited(_ input: [Float], block: Int, gain: Float, ceiling: Float) -> [Float] {
            var l = Limiter(sampleRate: 48_000, channels: 2), left = input, right = input.map { -$0 / 2 }
            left.withUnsafeMutableBufferPointer { a in right.withUnsafeMutableBufferPointer { b in
                for i in stride(from: 0, to: input.count, by: block) {
                    _ = l.process([a.baseAddress! + i, b.baseAddress! + i], frames: min(block, input.count - i), gain: gain, ceiling: ceiling)
                }
            } }
            return zip(left, right).allSatisfy({ abs($0 + 2 * $1) < 1e-4 }) ? left : []      // empty = channels got different gains
        }
        let tone = (0..<240_000).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) }
        let ahead = Limiter(sampleRate: 48_000, channels: 2).lookahead
        let quiet = limited(tone.map { $0 * 0.05 }, block: 512, gain: 10, ceiling: 0.89)
        guard quiet.count == tone.count, (ahead..<tone.count).allSatisfy({ abs(quiet[$0] - tone[$0 - ahead] * 0.5) < 1e-5 }) else {
            fputs("SELFTEST FAIL: limiter changed quiet sound\n", stderr); return false
        }
        let original = limited(tone, block: 512, gain: 1, ceiling: 1)
        guard original.count == tone.count, (ahead..<tone.count).allSatisfy({ original[$0] == tone[$0 - ahead] }) else {
            fputs("SELFTEST FAIL: limiter changed sound at the original level\n", stderr); return false
        }
        let loud = limited(tone, block: 512, gain: 10, ceiling: 0.89)
        guard loud.count == tone.count, loud.allSatisfy({ abs($0) <= 0.89 }),
              (192_000..<240_000).allSatisfy({ abs(loud[$0] - tone[$0 - ahead] * 0.89) < 0.01 }) else {
            fputs("SELFTEST FAIL: limiter cut loud sound off\n", stderr); return false
        }
        guard loud == limited(tone, block: 333, gain: 10, ceiling: 0.89) else {
            fputs("SELFTEST FAIL: limiter depends on the buffer size\n", stderr); return false
        }
        // Delay shift: the tone stays a clean tone while it moves by 20 ms either way, and is untouched afterwards.
        for move in [960, -960] {
            var shifter = DelayShift(channels: 1), input = (0..<300_000).map { Float(sin(2 * Double.pi * 1000 * Double($0) / 48_000)) }
            shifter.shift(by: move, fast: true)
            var out: [Float] = []
            input.withUnsafeMutableBufferPointer { p in
                for i in stride(from: 0, to: 299_520, by: 512) { out += shifter.process([p.baseAddress! + i], frames: 512)[0] }
            }
            let steady = out.dropFirst(64)                                                  // the tone starts abruptly
            let steepest = zip(steady.dropFirst(), steady).map { abs($0 - $1) }.max() ?? 1      // a click would stand out
            guard out.count == 299_520 + move, steepest < 0.1325, out.map({ abs($0) }).max()! < 1.001,
                  (250_000..<298_000).allSatisfy({ out[$0] == input[$0 - 16 - move] }) else {
                fputs("SELFTEST FAIL: delay shift by \(move) samples (\(out.count) out, steepest \(steepest))\n", stderr); return false
            }
        }
        // One-click update: release parsing, and the signature check with the shipped public key.
        let json = #"{"tag_name":"v1.2.0","html_url":"https://x/r","body":"**New** thing\n\n---\n\n新东西\n\nSHA-256: `ab`","assets":[{"name":"Macap-v1.2.0-macOS-arm64.dmg","browser_download_url":"https://x/a.dmg"},{"name":"Macap-v1.2.0-macOS-arm64.dmg.sig","browser_download_url":"https://x/a.dmg.sig"}]}"#
        guard let rel = UpdateCheck.parse(Data(json.utf8)), rel.version == "1.2.0", rel.dmg?.lastPathComponent == "a.dmg",
              rel.signature?.lastPathComponent == "a.dmg.sig", rel.summary().hasPrefix(Lang.current == .zh ? "新东西" : "New thing") else {
            fputs("SELFTEST FAIL: update release parsing\n", stderr); return false
        }
        let noSig = #"{"tag_name":"v1.1.0","assets":[{"name":"Macap.dmg","browser_download_url":"https://x/a.dmg"}]}"#
        if UpdateCheck.parse(Data(noSig.utf8))?.signature != nil { fputs("SELFTEST FAIL: update signature found where there is none\n", stderr); return false }
        let signed = Data("macap update selftest".utf8)
        let sig = "wI0oD5NPMRlhVlQb4IrHk6fbVic8FsE2GsCDfqMDaE8TiR2bQGZahNs1GQwn3zEZca3E32mGqGpWQgDdMUQGAw=="
        if !Updater.verify(signed, signature: sig) || Updater.verify(signed + Data([0]), signature: sig) {
            fputs("SELFTEST FAIL: update signature check\n", stderr); return false
        }
        let os26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)
        for (minimum, ok) in [("26.0", true), ("26.1", true), ("26.1.1", false), ("27.0", false), ("14", true), (nil, true)] as [(String?, Bool)]
            where Updater.runs(minimum: minimum, on: os26) != ok {
            fputs("SELFTEST FAIL: update runs(minimum: \(minimum ?? "nil")) on 26.1 should be \(ok)\n", stderr); return false
        }
        for (now, last, due) in [(1000.0 + 3599, 1000.0, false), (1000.0 + 3600, 1000.0, true), (5000.0, 0.0, true)]
            where UpdateCheck.due(now: now, lastCheck: last) != due {
            fputs("SELFTEST FAIL: update check due(\(now), \(last)) should be \(due)\n", stderr); return false
        }
        typealias B = SystemBenchmark
        func picked(_ p50s: [Double]) -> String {
            let e = zip(B.plan, p50s).map { B.Entry(mode: $0.0.mode, maxWidth: $0.0.maxWidth, p50: $0.1, p95: $0.1, verdict: B.verdict(p50: $0.1, p95: $0.1)) }
            let (b, a) = B.pick(e)
            return "\(b?.mode.title ?? "-")/\(a?.mode.title ?? "-")"
        }
        let cases: [([Double], (Mode?, Mode?))] = [
            ([9, 26, 36, 40], (.tiled, nil)),            // M1 Pro
            ([9, 26, 32, 40], (.tiled, .tiledMid)),      // Sharp only just misses
            ([9, 20, 24, 27], (.tiledHigh, nil)),        // fast chip: everything fits
            ([9, 32, 40, 50], (.single, .tiled)),        // Balanced only just misses
            ([40, 50, 60, 70], (nil, nil)),              // nothing fits
        ]
        for (p50s, want) in cases where picked(p50s) != "\(want.0?.title ?? "-")/\(want.1?.title ?? "-")" {
            fputs("SELFTEST FAIL: system benchmark pick for \(p50s) gave \(picked(p50s))\n", stderr); return false
        }
        if let failed = SchedulerSelfTest.run() { fputs("SELFTEST FAIL: scheduler, \(failed)\n", stderr); return false }

        // Hosted CI runs in a VM without a dependable GPU: stop before the engine checks.
        if ProcessInfo.processInfo.environment["MACAP_SELFTEST_NO_GPU"] == "1" {
            print(String(format: "Macap selftest: PASS without GPU (ownership, Mach ring, non-propagating lease, logic, scheduler, fast-fail=%.1f ms, delivery=%.2f ms)", fastMs, measuredDelivMs))
            return true
        }

        // 5. The system engine makes in-between pictures: Fast (one pass) and Balanced (4 tiles).
        var engineP50: [Double] = []
        for (m, w, h) in [(Mode.single, 1920, 1080), (Mode.tiled, 2560, 1440)] {
            let took = SystemBenchmark.time(m, w, h)
            if took.isEmpty { fputs("SELFTEST FAIL: system interpolation (\(m.title)) made no picture\n", stderr); return false }
            engineP50.append(percentile(took, 0.5))
        }

        print(String(format: "Macap selftest: PASS (ownership, Mach ring, non-propagating lease, logic, scheduler, engine Fast %.1f ms Balanced %.1f ms, fast-fail=%.1f ms, delivery=%.2f ms)", engineP50[0], engineP50[1], fastMs, measuredDelivMs))
        return true
    }
}

// MARK: - Window source (PS Remote Play away from home)

/// Another app's window as the video source, for PS Remote Play when the capture card is at home.
/// ScreenCaptureKit copies the window only when it changes, and network jitter moves those copies around, so a
/// 60 Hz clock hands the newest copy to the pipeline. The pipeline then sees what a capture card sends: a steady
/// 60 Hz signal that carries a 30 fps game twice per picture.
final class WindowCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    static let remotePlay = "com.playstation.RemotePlay"
    static let prefPrefix = "window:"
    static var remotePlayPref: String { prefPrefix + remotePlay }
    /// The Remote Play stream is at most 1080p, so a larger copy only costs interpolation time.
    let width = 1920, height = 1080
    var onFrame: ((CVPixelBuffer, CMTime, CMTime) -> Void)?
    var onStop: ((String) -> Void)?
    private(set) var appName = ""
    private(set) var crop = CGRect.zero
    private var stream: SCStream?
    private var windowID: CGWindowID = 0
    private var windowFrame = CGRect.zero
    private let samples = DispatchQueue(label: "window.samples", qos: .userInteractive)
    private let ticks: DispatchQueue
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var nextTick = 0.0, tickCount = 0

    init(deliveryQueue: DispatchQueue) { ticks = deliveryQueue }

    /// "window:<bundle id or app name>" -> the target; nil for a capture device name.
    static func target(fromPref pref: String) -> String? {
        pref.hasPrefix(prefPrefix) ? String(pref.dropFirst(prefPrefix.count)) : nil
    }

    private static func matches(_ target: String, bundleID: String?, name: String?) -> Bool {
        bundleID == target || (name.map { $0.localizedCaseInsensitiveContains(target) } ?? false)
    }

    /// Cheap check for the reconnect loop: does the app have a normal window now?
    static func isAvailable(_ target: String) -> Bool {
        let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0, let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let b = w[kCGWindowBounds as String] as? [String: Double], (b["Width"] ?? 0) > 200 else { return false }
            return matches(target, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                           name: w[kCGWindowOwnerName as String] as? String)
        }
    }

    /// The picture inside the window, in window points from the top left: the largest 16:9 area below the title bar.
    static func videoRect(windowFrame f: CGRect) -> CGRect {
        let fullscreen = NSScreen.screens.contains { abs($0.frame.width - f.width) < 2 && abs($0.frame.height - f.height) < 2 }
        let top: CGFloat = fullscreen ? 0 : 28
        let areaW = f.width, areaH = max(1, f.height - top)
        let w = min(areaW, areaH * 16 / 9), h = w * 9 / 16
        return CGRect(x: ((areaW - w) / 2).rounded(), y: (top + (areaH - h) / 2).rounded(), width: w.rounded(), height: h.rounded())
    }

    private func configuration() -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = width; c.height = height
        c.sourceRect = crop
        c.scalesToFit = true
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        c.queueDepth = 8          // the 60 Hz clock and the pipeline each hold copies for a while
        c.showsCursor = false
        c.ignoreShadowsSingleWindow = true
        return c
    }

    /// Blocks up to a few seconds (window list, then stream start). Returns nil on success, else why it failed.
    func start(target: String) -> String? {
        let got = DispatchSemaphore(value: 0)
        var content: SCShareableContent?, listError: Error?
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { c, e in content = c; listError = e; got.signal() }
        guard got.wait(timeout: .now() + 5) == .success else { return "window list timed out" }
        guard let content else { return "no permission: \(listError?.localizedDescription ?? "unknown")" }
        let candidates = content.windows.filter {
            $0.windowLayer == 0 && $0.frame.width > 200 && $0.frame.height > 150
                && Self.matches(target, bundleID: $0.owningApplication?.bundleIdentifier, name: $0.owningApplication?.applicationName)
        }
        // Prefer a window on the current Space; among those, the largest.
        guard let w = candidates.max(by: { ($0.isOnScreen ? 1 : 0, $0.frame.width * $0.frame.height) < ($1.isOnScreen ? 1 : 0, $1.frame.width * $1.frame.height) }) else {
            return "no window"
        }
        appName = w.owningApplication?.applicationName ?? target
        windowID = w.windowID; windowFrame = w.frame
        crop = Self.videoRect(windowFrame: w.frame)
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: w), configuration: configuration(), delegate: self)
        do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: samples) } catch { return "stream output: \(error.localizedDescription)" }
        let started = DispatchSemaphore(value: 0)
        var startError: Error?
        s.startCapture { e in startError = e; started.signal() }
        guard started.wait(timeout: .now() + 5) == .success else { return "capture start timed out" }
        if let startError { return "capture start: \(startError.localizedDescription)" }
        stream = s
        startClock()
        return nil
    }

    func stop() {
        timer?.cancel(); timer = nil
        stream?.stopCapture { _ in }
        stream = nil
        lock.lock(); latest = nil; lock.unlock()
    }

    private func startClock() {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: ticks)
        let period = 1.0 / 60.0
        nextTick = CMTimeGetSeconds(hostNow())
        t.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .nanoseconds(0))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CMTimeGetSeconds(hostNow())
            // Stamp the ideal tick, as a card stamps its own clock; after a stall, pick the cadence up again.
            if now - nextTick > 0.05 { nextTick = now }
            let pts = CMTime(seconds: nextTick, preferredTimescale: 1_000_000_000)
            nextTick += period
            tickCount += 1
            if tickCount % 60 == 0 { followWindow() }
            lock.lock(); let pb = latest; lock.unlock()
            if let pb { onFrame?(pb, pts, hostNow()) }
        }
        timer = t
        t.resume()
    }

    /// Keep the crop on the picture when the window is moved between full screen and a window, or resized.
    private func followWindow() {
        guard let stream, let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
              let b = info[kCGWindowBounds as String] as? [String: Double] else { return }
        let f = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        guard abs(f.width - windowFrame.width) > 1 || abs(f.height - windowFrame.height) > 1 else { return }
        windowFrame = f
        crop = Self.videoRect(windowFrame: f)
        stream.updateConfiguration(configuration()) { e in
            Log.shared.line("window source: resized to \(Int(f.width))x\(Int(f.height)) pt, picture \(self.crop)" + (e.map { ", update failed: \($0.localizedDescription)" } ?? ""))
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        lock.lock(); latest = pb; lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        timer?.cancel(); timer = nil
        onStop?(error.localizedDescription)
    }
}

/// What the benchmark dialog shows, and the preset its Apply button sets.
struct BenchmarkResult {
    let summary: String
    let preset: (mode: Mode, maxWidth: Int)?
}

// MARK: - System interpolation benchmark (macOS 26)

/// Times each system mode on synthetic moving pictures over the path the live pipeline runs per picture (scale, cut,
/// engine, stitch), each at the resolution it is meant for, and recommends the sharpest mode that holds 60 fps.
enum SystemBenchmark {
    /// A new picture arrives every 33.3 ms; a two-picture buffer absorbs single slow ones, so the median decides.
    /// M1 Pro, 14 runs in and out of the app: Balanced p50 25.5–30.8, p95 26–38 ms; live it holds 60 fps with p95
    /// 35–41 ms and spikes to 45. Sharp p50 35.4–39.7 ms, and live it skips about 4 pictures/s.
    static let stableP50Ms = 31.0, stableP95Ms = 45.0, marginalP50Ms = 33.0
    static let plan: [(mode: Mode, maxWidth: Int)] = [(.single, 1920), (.tiled, 2560), (.tiledMid, 2560), (.tiledHigh, 0)]

    enum Verdict { case stable, marginal, tooSlow, notRun }
    struct Entry {
        let mode: Mode, maxWidth: Int, p50: Double, p95: Double, verdict: Verdict
        var label: String { "\(mode.title) (\(maxWidth == 0 ? "4K" : maxWidth == 2560 ? "2K" : "1080p"))" }
    }

    static func verdict(p50: Double, p95: Double) -> Verdict {
        if p50 <= stableP50Ms && p95 <= stableP95Ms { return .stable }
        return p50 <= marginalP50Ms ? .marginal : .tooSlow
    }

    /// Two NV12 pictures of blocky texture, the second shifted 12 px right and 6 px down.
    private static func pictures(_ w: Int, _ h: Int) -> [CVPixelBuffer] {
        (0..<2).compactMap { idx in
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &pb)
            guard let pb else { return nil }
            CVPixelBufferLockBaseAddress(pb, [])
            let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
            let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
            let yb = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), ub = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for r in 0..<h {
                let row = y + r * yb, by = (r + idx * 6) / 16
                for c in 0..<w {
                    let bx = (c + idx * 12) / 16
                    row[c] = UInt8(truncatingIfNeeded: 16 + ((bx &* 73 ^ by &* 151) &* 2654435761) >> 24 % 220)
                }
            }
            for r in 0..<(h / 2) { memset(uv + r * ub, 128, w) }
            CVPixelBufferUnlockBaseAddress(pb, [])
            return pb
        }
    }

    /// Engine time per picture, ms, for one mode at one source size. Stops early when it is clearly too slow.
    static func time(_ mode: Mode, _ w: Int, _ h: Int) -> [Double] {
        let pics = pictures(w, h)
        guard pics.count == 2 else { return [] }
        let warmup = 4, count = 24
        var took: [Double] = []
        var step: ((CVPixelBuffer, Int) -> Bool)?
        if mode == .single, let it = Interpolator(sourceWidth: w, sourceHeight: h) {
            var prev: CVPixelBuffer?
            step = { src, k in
                guard let s = it.prepare(src) else { return false }
                if let p = prev, it.midpoint(previous: p, current: s, previousPTS: CMTime(value: CMTimeValue(k - 1), timescale: 30),
                                             currentPTS: CMTime(value: CMTimeValue(k), timescale: 30)) == nil { return false }
                prev = s; return true
            }
        } else if mode.isTiled, let it = TiledInterpolator(mode.grid) {
            var prev: [CVPixelBuffer]?
            step = { src, k in
                guard let work = it.work(from: src), let tiles = it.crop(work) else { return false }
                if let p = prev, it.midpoint(previous: p, current: tiles, previousPTS: CMTime(value: CMTimeValue(k - 1), timescale: 30),
                                             currentPTS: CMTime(value: CMTimeValue(k), timescale: 30), like: work) == nil { return false }
                prev = tiles; return true
            }
        }
        guard let step else { return [] }
        for k in 0..<(warmup + count) {
            let t0 = CACurrentMediaTime()
            guard step(pics[k % 2], k) else { return [] }
            if k > warmup { took.append((CACurrentMediaTime() - t0) * 1000) }
            if took.count >= 5 && percentile(took, 0.5) > 45 { break }
        }
        return took
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The highest stable mode (else the highest marginal one), and a higher mode that only just misses.
    static func pick(_ entries: [Entry]) -> (best: Entry?, alternative: Entry?) {
        guard let i = entries.lastIndex(where: { $0.verdict == .stable }) ?? entries.lastIndex(where: { $0.verdict == .marginal }) else { return (nil, nil) }
        return (entries[i], entries[(i + 1)...].last { $0.verdict == .marginal })
    }

    private static func measure(_ mode: Mode, _ w: Int, _ h: Int) -> (p50: Double, p95: Double) {
        let took = autoreleasepool { time(mode, w, h) }
        return took.isEmpty ? (999, 999) : (percentile(took, 0.5), percentile(took, 0.95))
    }

    static func run(onProgress: ((String) -> Void)? = nil) -> BenchmarkResult {
        var entries: [Entry] = []
        var slower = false
        for p in plan {
            if slower { entries.append(Entry(mode: p.mode, maxWidth: p.maxWidth, p50: 0, p95: 0, verdict: .notRun)); continue }
            onProgress?(tr("测速：", "Benchmark: ") + p.mode.title + "…")
            let (w, h) = p.maxWidth == 0 ? (3840, 2160) : p.maxWidth == 2560 ? (2560, 1440) : (1920, 1080)
            var (p50, p95) = measure(p.mode, w, h)
            if verdict(p50: p50, p95: p95) != .stable {   // a short spike from another app must not cost a mode: try once more
                let again = measure(p.mode, w, h)
                if again.p50 < p50 { (p50, p95) = again }
            }
            let v = verdict(p50: p50, p95: p95)
            entries.append(Entry(mode: p.mode, maxWidth: p.maxWidth, p50: p50, p95: p95, verdict: v))
            slower = v == .tooSlow   // the modes are in order of cost: skip the rest
        }
        let (best, alternative) = pick(entries)

        let chip = sysctlString("machdep.cpu.brand_string"), model = sysctlString("hw.model")
        var lines = [tr("芯片：", "Chip: ") + (chip.isEmpty ? "Apple Silicon" : chip) + (model.isEmpty ? "" : " (\(model))"),
                     String(format: tr("系统补帧。稳定 60 帧需要每张 ≤ %.0f ms", "System interpolation. A steady 60 fps needs ≤ %.0f ms per picture"), stableP50Ms),
                     ""]
        for e in entries {
            switch e.verdict {
            case .notRun: lines.append(e.label + tr("：没有测，比上一档更慢", ": not run, slower than the mode above"))
            default:
                let word = e.verdict == .stable ? tr("稳定", "stable") : e.verdict == .marginal ? tr("勉强", "marginal") : tr("太慢", "too slow")
                lines.append(String(format: "%@: %.1f ms (p95 %.1f) %@", e.label, e.p50, e.p95, word))
            }
        }
        lines.append("")
        if let best {
            lines.append(tr("推荐：", "Recommended: ") + best.label)
            if let alternative {
                lines.append(tr("备选：", "Alternative: ") + alternative.label + tr("，复杂场景会跳过一些画面", ", skips some pictures in busy scenes"))
            }
        } else {
            lines.append(tr("推荐：", "Recommended: ") + Mode.pass.title)
        }
        Log.shared.line("system benchmark: " + entries.map { $0.verdict == .notRun ? $0.label + " not run" : String(format: "%@ p50 %.1f p95 %.1f", $0.label, $0.p50, $0.p95) }.joined(separator: " | "))
        return BenchmarkResult(summary: lines.joined(separator: "\n"), preset: best.map { ($0.mode, $0.maxWidth) })
    }
}

func runBenchmark(onProgress: ((String) -> Void)? = nil) -> BenchmarkResult { SystemBenchmark.run(onProgress: onProgress) }

/// `--benchmark`: print the benchmark this Mac's engine gets, without a window. Close Macap first, or it shares the engine.
if CommandLine.arguments.contains("--benchmark") {
    print(runBenchmark().summary)
    exit(0)
}

if opts.selftest {
    exit(RawUVCCapture.runSelfTest() ? 0 : 1)
}

if CommandLine.arguments.contains("--simulate") { exit(runSimulate(CommandLine.arguments)) }

// MARK: - Offline replay of saved samples

/// `--replay <sample dir>... [--out <dir> [--mid-only]] [--grid c r w h ox oy | --tiles 1|4]`: runs the system engine over
/// saved 1 s samples and writes, for every pair of consecutive pictures, both originals and the generated one (only the
/// generated one with --mid-only), then the engine time. Without --out it only times the engine.
func runReplay() -> Bool {
    let args = CommandLine.arguments
    guard let at = args.firstIndex(of: "--replay") else { return false }
    let dirs = args[(at + 1)...].prefix { !$0.hasPrefix("--") }
    let out = args.firstIndex(of: "--out").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }   // nil: time only
    runSystemReplay(dirs, out, midOnly: args.contains("--mid-only"))
    return true
}

func runSystemReplay(_ dirs: ArraySlice<String>, _ out: String?, midOnly: Bool) {
    struct Meta: Decodable { var width: Int; var height: Int; var frameBytes: Int; var frameCount: Int; var pixelFormat: String }
    if let out { try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true) }
    let tiled = opts.tiles == 1 && opts.grid == nil ? nil : TiledInterpolator(opts.grid ?? Grid.k2)
    var interp: Interpolator?
    var took: [Double] = []
    for dir in dirs {
        guard let m = try? JSONDecoder().decode(Meta.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/meta.json"))),
              let data = try? Data(contentsOf: URL(fileURLWithPath: dir + "/frames.nv12")) else { print("skip \(dir)"); continue }
        if tiled == nil && interp == nil { interp = Interpolator(sourceWidth: m.width, sourceHeight: m.height) }
        let name = (dir as NSString).lastPathComponent
        var prevTiles: [CVPixelBuffer]?, prevScaled: CVPixelBuffer?, prevShown: CVPixelBuffer?
        for k in 0..<m.frameCount {
            var pb: CVPixelBuffer?
            let ost: OSType = m.pixelFormat == "420f" ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            CVPixelBufferCreate(nil, m.width, m.height, ost, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &pb)
            guard let pb else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            data.withUnsafeBytes { raw in
                let src = raw.baseAddress! + k * m.frameBytes
                let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!, uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!
                let yb = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), ub = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                for r in 0..<m.height { memcpy(y + r * yb, src + r * m.width, m.width) }
                for r in 0..<(m.height / 2) { memcpy(uv + r * ub, src + m.width * m.height + r * m.width, m.width) }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let pts = CMTime(value: CMTimeValue(k + 1), timescale: 30), prevPTS = CMTime(value: CMTimeValue(k), timescale: 30)
            let t0 = CACurrentMediaTime()
            var mid: CVPixelBuffer?, shown: CVPixelBuffer?
            if let tiled {
                guard let w = tiled.work(from: pb), let tiles = tiled.crop(w) else { continue }
                if let p = prevTiles { mid = tiled.midpoint(previous: p, current: tiles, previousPTS: prevPTS, currentPTS: pts, like: w) }
                prevTiles = tiles; shown = w
            } else if let interp {
                guard let s = interp.prepare(pb) else { continue }
                if let p = prevScaled { mid = interp.midpoint(previous: p, current: s, previousPTS: prevPTS, currentPTS: pts) }
                prevScaled = s; shown = s
            }
            if mid != nil && k > 1 { took.append((CACurrentMediaTime() - t0) * 1000) }
            if let out, let mid, let p = prevShown, let shown {
                let base = "\(out)/\(name)_\(k)"
                savePNG(mid, base + "_mid.png")
                if !midOnly { savePNG(p, base + "_a.png"); savePNG(shown, base + "_b.png") }
            }
            prevShown = shown
        }
    }
    if !took.isEmpty { print(String(format: "engine p50 %.2f p95 %.2f ms over %d pictures", percentile(took, 0.5), percentile(took, 0.95), took.count)) }
}

if runReplay() { exit(0) }

// MARK: - Update check

/// A release on GitHub: its version, page, notes and the files of the one-click update.
struct Release {
    let version: String
    let page: URL
    let notes: String      // Markdown: English, a "---" line, Chinese
    let dmg: URL?
    let signature: URL?    // "<dmg>.sig": base64 Ed25519 signature of the .dmg (from 1.1.1)

    /// The notes in the interface language as plain text, at most `limit` characters.
    func summary(limit: Int = 700) -> String {
        let parts = notes.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n---\n")
        var text = Lang.current == .zh && parts.count > 1 ? parts[1] : parts[0]
        text = text.components(separatedBy: "\n").filter { !$0.hasPrefix("SHA-256") && !$0.hasPrefix("**Upgrade") && !$0.hasPrefix("**升级") }.joined(separator: "\n")
        for s in ["**", "`", "### "] { text = text.replacingOccurrences(of: s, with: "") }
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}

/// Asks GitHub for the latest release at each launch (reusing an answer under an hour old) and once a day while Macap
/// runs. It sends one plain GET with no user data. A newer release is offered in a dialog (`AppDelegate.offerUpdate`).
enum UpdateCheck {
    static let releasesPage = URL(string: "https://github.com/M2cha4l/Macap/releases/latest")!
    /// `--update-feed <url>` (tests only): read the release from this URL, for example a file:// JSON in GitHub's format,
    /// check even without saved settings, and save nothing.
    static let feed: URL? = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--update-feed"), i + 1 < a.count else { return nil }
        return a[i + 1].hasPrefix("/") ? URL(fileURLWithPath: a[i + 1]) : URL(string: a[i + 1])
    }()
    private static var api: URL { feed ?? URL(string: "https://api.github.com/repos/M2cha4l/Macap/releases/latest")! }
    private static var ud: UserDefaults { .standard }
    private static var saves: Bool { Prefs.enabled && feed == nil }
    static var enabled: Bool {
        get { ud.object(forKey: "pref.updateCheck") as? Bool ?? true }
        set { ud.set(newValue, forKey: "pref.updateCheck") }
    }
    /// A version the player chose to skip: automatic checks do not offer it again; "Check for Updates…" still does.
    static var skipped: String? {
        get { saves ? ud.string(forKey: "pref.updateSkip") : nil }
        set { if saves { ud.set(newValue, forKey: "pref.updateSkip") } }
    }
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    /// The newer release found by the last check, if any.
    private(set) static var newer: Release?

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    static let reuseSeconds = 3_600.0
    static func due(now: Double, lastCheck: Double) -> Bool { now - lastCheck >= reuseSeconds }

    /// GitHub's release JSON to a `Release`; nil when it lacks a tag.
    static func parse(_ data: Data) -> Release? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = j["tag_name"] as? String else { return nil }
        let assets = (j["assets"] as? [[String: Any]] ?? []).compactMap { a -> (String, URL)? in
            guard let n = a["name"] as? String, let u = (a["browser_download_url"] as? String).flatMap(URL.init(string:)) else { return nil }
            return (n, u)
        }
        let dmg = assets.first { $0.0.hasSuffix(".dmg") }
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                       page: (j["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPage,
                       notes: j["body"] as? String ?? "",
                       dmg: dmg?.1, signature: dmg.flatMap { d in assets.first { $0.0 == d.0 + ".sig" }?.1 })
    }

    /// Fetches the latest release; calls back on the main queue with it, or nil on any failure.
    static func fetch(_ done: @escaping (Release?) -> Void) {
        if api.isFileURL { let r = (try? Data(contentsOf: api)).flatMap(parse); DispatchQueue.main.async { done(r) }; return }
        var req = URLRequest(url: api, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Macap", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let r = (resp as? HTTPURLResponse)?.statusCode == 200 ? data.flatMap(parse) : nil
            DispatchQueue.main.async { done(r) }
        }.resume()
    }

    /// Checks at launch and then once a day while Macap runs. Each version is offered once per run, and never when skipped.
    static func startAutomatic(_ found: @escaping (Release) -> Void) {
        guard saves || feed != nil else { return }
        automatic(found)
        Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { _ in automatic(found) }
    }

    private static var announced: String?

    private static func automatic(_ found: @escaping (Release) -> Void) {
        guard enabled || feed != nil else { return }
        // A recent answer with nothing newer saves the request. A newer one is fetched again for its files.
        if saves, !due(now: Date().timeIntervalSince1970, lastCheck: ud.double(forKey: "pref.updateCheckedAt")),
           let v = ud.string(forKey: "pref.updateLatest"), !isNewer(v, than: current) { return }
        fetch { r in
            guard let r else { return }
            if saves {
                ud.set(Date().timeIntervalSince1970, forKey: "pref.updateCheckedAt")
                ud.set(r.version, forKey: "pref.updateLatest")
            }
            guard isNewer(r.version, than: current) else { return }
            newer = r
            guard announced != r.version, skipped != r.version else { return }
            announced = r.version
            Log.shared.line("update available: \(r.version) (this copy \(current))")
            found(r)
        }
    }

    /// From the Help menu: checks now and always answers.
    static func now(found: @escaping (Release) -> Void, say: @escaping (String) -> Void) {
        fetch { r in
            guard let r else { say(tr("检查更新失败，请检查网络", "Could not check for updates. Check the network.")); return }
            if saves {
                ud.set(Date().timeIntervalSince1970, forKey: "pref.updateCheckedAt")
                ud.set(r.version, forKey: "pref.updateLatest")
            }
            if isNewer(r.version, than: current) { newer = r; found(r) } else { say(tr("已经是最新版本 %@", "Macap %@ is up to date", current)) }
        }
    }
}

/// One-click update. Downloads the .dmg and its signature, checks the signature with the public key below, copies the
/// new app next to this one, then a small script swaps the two after Macap quits and opens the new one. The private key
/// lives only on the release Mac (`tools/sign_update.swift`), so a changed or substituted .dmg is refused.
enum Updater {
    static let publicKey = "S3BsbQntZI5BhqpIAdVseCqGgB5J+ILVIgCYTzts4gk="

    enum Failure: Error {
        case cannotReplace, noSignature, download, signature, mount, wrongApp(String), needsMacOS(String), copy
        var text: String {
            switch self {
            case .cannotReplace: return tr("Macap 不在可以替换的位置（比如还在磁盘映像里）。", "Macap cannot replace itself where it is (for example, still inside the disk image).")
            case .noSignature: return tr("这个版本没有签名，不能一键安装。", "This version has no signature, so it cannot be installed in one step.")
            case .download: return tr("下载失败，请检查网络。", "The download failed. Check the network.")
            case .signature: return tr("下载的文件签名不对，已经丢弃。", "The download does not match its signature and was discarded.")
            case .mount: return tr("打不开下载的磁盘映像。", "The downloaded disk image could not be opened.")
            case .wrongApp(let why): return tr("下载的 app 不对：", "The downloaded app is not right: ") + why
            case .needsMacOS(let v): return tr("这个版本需要 macOS %@ 或更新。请继续使用当前版本。", "This version needs macOS %@ or later. Keep using this version.", v)
            case .copy: return tr("复制新版本失败。", "Copying the new version failed.")
            }
        }
    }

    /// This copy, when it can replace itself: not inside a disk image, not translocated, in a folder it may write.
    static var replaceableBundle: URL? {
        let b = Bundle.main.bundleURL, p = b.path
        if p.hasPrefix("/Volumes/") || p.contains("/AppTranslocation/") { return nil }
        return FileManager.default.isWritableFile(atPath: b.deletingLastPathComponent().path) ? b : nil
    }

    /// Whether a bundle with `LSMinimumSystemVersion` = `minimum` runs on `os`. A missing value runs anywhere.
    static func runs(minimum: String?, on os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        guard let minimum else { return true }
        let need = minimum.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        let have = [os.majorVersion, os.minorVersion, os.patchVersion]
        for i in 0..<3 where need[i] != have[i] { return have[i] > need[i] }
        return true
    }

    static func verify(_ data: Data, signature: String) -> Bool {
        guard let sig = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              let pk = Data(base64Encoded: publicKey), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pk) else { return false }
        return key.isValidSignature(sig, for: data)
    }

    private static func get(_ url: URL) -> Data? {
        if url.isFileURL { return try? Data(contentsOf: url) }
        var req = URLRequest(url: url, timeoutInterval: 60); req.setValue("Macap", forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0); var out: Data?
        URLSession.shared.dataTask(with: req) { d, r, _ in if (r as? HTTPURLResponse)?.statusCode == 200 { out = d }; sem.signal() }.resume()
        sem.wait(); return out
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit(); return p.terminationStatus
    }

    /// Off the main thread: download, check and stage the new app. Calls back on the main queue with the staged app.
    static func prepare(_ r: Release, done: @escaping (Result<URL, Failure>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<URL, Failure> = {
                guard let here = replaceableBundle else { return .failure(.cannotReplace) }
                guard let dmgURL = r.dmg, let sigURL = r.signature else { return .failure(.noSignature) }
                guard let dmg = get(dmgURL), let sig = get(sigURL).flatMap({ String(data: $0, encoding: .utf8) }) else { return .failure(.download) }
                guard verify(dmg, signature: sig) else { Log.shared.line("update: signature check failed for \(r.version)"); return .failure(.signature) }
                let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macap-update-\(r.version)")
                try? FileManager.default.removeItem(at: work)
                try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let file = work.appendingPathComponent("Macap.dmg"), mnt = work.appendingPathComponent("mnt")
                guard (try? dmg.write(to: file)) != nil,
                      run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-mountpoint", mnt.path, file.path]) == 0 else { return .failure(.mount) }
                defer { run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mnt.path]) }
                let app = mnt.appendingPathComponent("Macap.app")
                let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
                guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier else { return .failure(.wrongApp(tr("标识不同", "a different bundle id"))) }
                guard info?["CFBundleShortVersionString"] as? String == r.version else { return .failure(.wrongApp(tr("版本号不对", "a different version"))) }
                let minimum = info?["LSMinimumSystemVersion"] as? String
                guard runs(minimum: minimum) else {
                    Log.shared.line("update: \(r.version) needs macOS \(minimum ?? "?"); this Mac has \(ProcessInfo.processInfo.operatingSystemVersionString)")
                    return .failure(.needsMacOS(minimum ?? "?"))
                }
                guard run("/usr/bin/codesign", ["--verify", "--strict", app.path]) == 0 else { return .failure(.wrongApp(tr("代码签名无效", "an invalid code signature"))) }
                let staged = here.deletingLastPathComponent().appendingPathComponent(".Macap-\(r.version)-update.app")
                try? FileManager.default.removeItem(at: staged)
                guard run("/usr/bin/ditto", [app.path, staged.path]) == 0 else { return .failure(.copy) }
                Log.shared.line("update: \(r.version) downloaded, signature valid, staged at \(staged.path)")
                return .success(staged)
            }()
            DispatchQueue.main.async { done(result) }
        }
    }

    /// Hands the swap to a script that waits for Macap to quit, puts the staged app in place and opens it, then quits.
    static func swapAndRelaunch(staged: URL) {
        guard let here = replaceableBundle else { return }
        let old = here.deletingLastPathComponent().appendingPathComponent(".Macap-\(UpdateCheck.current)-old.app")
        let script = """
        pid=$1; new=$2; app=$3; old=$4
        for i in $(seq 1 150); do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
        rm -rf "$old"
        mv "$app" "$old" || exit 1
        if mv "$new" "$app"; then rm -rf "$old"; else mv "$old" "$app"; exit 1; fi
        open "$app"
        """
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script, "macap-update", String(getpid()), staged.path, here.path, old.path]
        do { try p.run() } catch { Log.shared.line("update: could not start the swap: \(error)"); return }
        Log.shared.line("update: quitting so the new version can take the place of this one")
        Log.shared.flush()
        NSApp.terminate(nil)
    }
}

/// `--check-update [as <version>]`: prints the latest release and whether it is newer than this copy (or <version>).
if let at = CommandLine.arguments.firstIndex(of: "--check-update") {
    let args = CommandLine.arguments
    let mine = at + 2 < args.count && args[at + 1] == "as" ? args[at + 2] : UpdateCheck.current
    let sem = DispatchSemaphore(value: 0)
    var line = "update check failed"
    UpdateCheck.fetch { r in
        if let r { line = "latest \(r.version) (\(r.page.absoluteString)), this copy \(mine), newer: \(UpdateCheck.isNewer(r.version, than: mine) ? "yes" : "no"), one-click: \(r.signature != nil ? "yes" : "no")" }
        sem.signal()
    }
    while sem.wait(timeout: .now() + 0.05) == .timedOut { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    print(line)
    exit(0)
}



// MARK: - Pipeline

final class Pipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let layer = AVSampleBufferDisplayLayer()
    private let queue = DispatchQueue(label: "capture.interp", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let captureQueue = DispatchQueue(label: "capture.deliver", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let pendingLock = NSLock()
    private var pendingFrames = 0
    private var busySkips = 0   // new game pictures skipped because interpolation was still busy (not the game's own drops)
    private let benchLock = NSLock()
    private var _benchmarkPaused = false
    /// File input decodes in one loop that holds `queue` until the file ends; it takes this lock around each picture.
    private var feedingFile = false
    private let fileFrameLock = NSLock()
    func setBenchmarkPaused(_ paused: Bool) {
        benchLock.lock(); _benchmarkPaused = paused; benchLock.unlock()
        // Drain the picture in flight before benchmarking. `queue.sync` would wait forever behind the file loop.
        if feedingFile {
            fileFrameLock.lock(); if !paused { resetTiming() }; fileFrameLock.unlock()
        } else if paused {
            queue.sync {}
        } else {
            queue.async { self.resetTiming() }
        }
    }
    private var interp: Interpolator?
    private var prevScaled: CVPixelBuffer?
    private var tiled: TiledInterpolator?
    private var prevTiles: [CVPixelBuffer]?
    private var tiledFailed = false
    private var tiledMode: Mode?   // the mode the tile engine was built for: Balanced and Quality use different grids
    private(set) var mode: Mode = {
        if opts.initialModeOverride > 0 { return Mode(rawValue: opts.initialModeOverride) ?? .tiled }   // 4-6 were RIFE: Balanced
        if !opts.interpolate { return .pass }
        return opts.tiles > 1 ? .tiled : .single
    }()
    private var sourceW = 0, sourceH = 0
    private var fastSourceNoted = false
    var onStatus: ((String) -> Void)?          // short on-screen status line, called on the main queue
    var onStats: ((String) -> Void)?           // once a second while frames flow: "60.0 fps · 68 ms · 0 drops", main queue
    var onStreamStateChange: ((Bool) -> Void)? // true when video stream is active, false when idle/disconnected
    private(set) var isStreaming = false
    private func notifyStreamActive(_ active: Bool) {
        isStreaming = active
        DispatchQueue.main.async { self.onStreamStateChange?(active) }
    }
    private var deviceName = ""
    private let configLock = NSLock()
    private var selectedDevicePref = opts.device
    private var maxWidthPref = opts.maxWidth
    private var audioModePref = opts.audio
    private var audioGainDbPref = opts.audioGainDb
    private var audioVolumePref = opts.audioVolume
    private var targetFpsPref = opts.fps
    private var activeSourceFps = opts.fps
    private var reconnectTimer: Timer?
    private var fileReader: AVAssetReader?   // must outlive the decode loop
    private var prevPTS = CMTime.invalid
    let collector = SampleCollector()
    private let audioRefLock = NSLock()
    private var _audio: AudioDelay?
    private var audio: AudioDelay? {
        get { audioRefLock.lock(); defer { audioRefLock.unlock() }; return _audio }
        set { audioRefLock.lock(); _audio = newValue; audioRefLock.unlock() }
    }
    private let audioQueue = DispatchQueue(label: "capture.audio", qos: .userInteractive)

    var currentDevicePref: String { configLock.lock(); defer { configLock.unlock() }; return selectedDevicePref }
    var currentActiveDeviceName: String { deviceName }
    var currentSourceSize: String { sourceSize }
    var currentMaxWidth: Int { configLock.lock(); defer { configLock.unlock() }; return maxWidthPref }
    var currentAudioGainDb: Double { configLock.lock(); defer { configLock.unlock() }; return audioGainDbPref }
    var isAudioEnabled: Bool {
        configLock.lock(); defer { configLock.unlock() }
        return !audioModePref.isEmpty && audioVolumePref > 0.001
    }
    private func currentActiveSourceFps() -> Double { configLock.lock(); defer { configLock.unlock() }; return activeSourceFps }
    private func setActiveSourceFps(_ fps: Double) { configLock.lock(); activeSourceFps = fps; configLock.unlock() }
    // display refresh grid, updated from the screen's display link
    private let vsLock = NSLock()
    private var vsTarget = 0.0, vsPeriod = 0.0
    private var scheduler = Scheduler(config: SchedulerConfig(opts))
    private let trace = opts.trace.isEmpty ? nil : TraceWriter.open(opts.trace, config: SchedulerConfig(opts))
    private var holdMs: [Double] = []         // capture timestamp -> refresh on which the original appears

    func updateVsync(target: Double, period: Double) {
        vsLock.lock(); vsTarget = target; vsPeriod = period; vsLock.unlock()
    }

    // per-second stats
    private var frames = 0, mids = 0, lateMids = 0, lateOrig = 0, failed = 0
    private var deliveryMs: [Double] = [], readyMs: [Double] = [], interpMs: [Double] = []
    private var lastReport = hostNow()
    private var lastEnqueued = CMTime.invalid // presentation times must only move forward
    private var procMs: [Double] = []         // frame arrival -> handed to the display layer
    private var droppedMids = 0
    private var seamDiffs: [Double] = [], textureDiffs: [Double] = []
    private var lumaSteps: [Double] = []      // |mid brightness - average of its two neighbours|
    private var prevWorkLuma = 0.0
    private var sourceSize = ""
    private(set) var usingRawUSB = opts.rawUSB
    private var rawCapture: RawUVCCapture?
    private var windowCapture: WindowCapture?
    private var screenAccessAsked = false
    var usingWindow: Bool { windowCapture != nil }
    private var switchingSource = false

    private func setupDisplayAndInterpolators(width: Int, height: Int) {
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: hostClock, timebaseOut: &tb)
        if let tb {
            CMTimebaseSetTime(tb, time: hostNow())
            CMTimebaseSetRate(tb, rate: 1)
            layer.controlTimebase = tb
        }
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        queue.sync {
            self.prepareInterpolators(width: width, height: height)
        }
    }

    private func attachCaptureAudio(to sess: AVCaptureSession, videoName: String, videoModelID: String) {
        configLock.lock()
        let audioMode = audioModePref
        let gain = audioGainDbPref
        let vol = audioVolumePref
        configLock.unlock()
        guard !audioMode.isEmpty else { return }
        let devs = audioDevices()
        let candidates = devs.map {
            CaptureAudioMatch.Candidate(name: $0.localizedName, modelID: $0.modelID, uniqueID: $0.uniqueID, external: $0.deviceType == .external)
        }
        guard let i = CaptureAudioMatch.pick(mode: audioMode, videoName: videoName, videoModelID: videoModelID, candidates: candidates) else {
            Log.shared.line("audio: no input matched \"\(audioMode)\" for \(videoName); audio inputs: \(devs.map(\.localizedName).joined(separator: ", ")) (choose one with --audio <name>)")
            return
        }
        let mic = devs[i]
        guard let micIn = try? AVCaptureDeviceInput(device: mic), sess.canAddInput(micIn) else {
            Log.shared.line("audio: could not open \(mic.localizedName)")
            return
        }
        sess.addInput(micIn)
        let delayed = AudioDelay(gainDb: gain, volume: vol)
        delayed.session = sess
        let aout = AVCaptureAudioDataOutput()
        aout.setSampleBufferDelegate(delayed, queue: audioQueue)
        if sess.canAddOutput(aout) { sess.addOutput(aout); audio = delayed }
        Log.shared.line("audio: \(mic.localizedName) (delayed to match the picture, volume \(vol))")
    }

    private func clearAVSession() {
        windowCapture?.stop(); windowCapture = nil
        NotificationCenter.default.removeObserver(self, name: .AVCaptureDeviceWasDisconnected, object: nil)
        NotificationCenter.default.removeObserver(self, name: .AVCaptureSessionRuntimeError, object: session)
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        for old in session.inputs { session.removeInput(old) }
        for old in session.outputs { session.removeOutput(old) }
        session.commitConfiguration()
        let oldAudio = audio
        audio = nil
        if let oldAudio {
            audioQueue.sync { oldAudio.stopEngine() }
        }
    }

    private func makeRawCaptureAndConnect(modeName: String) -> (raw: RawUVCCapture, ok: Bool, width: Int, height: Int, usbSpeed: Int, reason: String) {
        let raw = RawUVCCapture()
        raw.onFrame = { [weak self] pb, pts, arrival in
            guard let self else { return }
            self.captureQueue.async {
                self.deliverFrame(pb, pts: pts, arrival: arrival)
            }
        }
        // Install onAudio BEFORE start() launches the reader thread so the closure reference is never mutated concurrently.
        raw.onAudio = { [weak self] pcm in
            guard let self else { return }
            self.audioQueue.async {
                self.audio?.ingestPCM16Stereo(pcm)
            }
        }
        raw.onUnexpectedExit = { [weak self] in
            self?.handleRawUSBUnexpectedExit()
        }
        configLock.lock(); let wantAud = !audioModePref.isEmpty; configLock.unlock()
        let res = raw.start(modeName: modeName, wantAudio: wantAud)
        return (raw, res.ok, res.width, res.height, res.usbSpeed, res.reason)
    }

    private func finishActivateRawUSB(_ raw: RawUVCCapture, modeName: String, width: Int, height: Int, usbSpeed: Int) {
        rawCapture = raw
        usingRawUSB = true
        setActiveSourceFps(modeName.hasSuffix("60") ? 60.0 : 30.0)
        if deviceName.isEmpty { deviceName = "USB 3.2 Capture" }
        sourceSize = "\(width)x\(height)"

        let linkSpeed = usbSpeed & 0xFF
        let hasHelperAudio = (usbSpeed & RawUVCCapture.readyFlagHelperAudio) != 0
        let capturedWhole = (usbSpeed & RawUVCCapture.readyFlagCapturedDevice) != 0

        configLock.lock()
        let wantAud = !audioModePref.isEmpty
        let gain = audioGainDbPref
        let vol = audioVolumePref
        configLock.unlock()

        if wantAud {
            if hasHelperAudio {
                audio = AudioDelay(gainDb: gain, volume: vol)
                Log.shared.line("audio: \(deviceName) (raw-usb 48kHz PCM, delayed to match the picture, volume \(vol))")
            } else if !capturedWhole {
                session.beginConfiguration()
                attachCaptureAudio(to: session, videoName: deviceName,
                                   videoModelID: videoDevices().first { $0.localizedName == deviceName }?.modelID ?? "")
                session.commitConfiguration()
                if !session.inputs.isEmpty { session.startRunning() }
            } else {
                Log.shared.line("warning: raw-usb captured whole device but UAC audio interface was unavailable")
            }
        }

        setupDisplayAndInterpolators(width: width, height: height)
        notifyStreamActive(true)
        Log.shared.line("device: \(deviceName) (raw-usb \(linkSpeed >= 5 ? "10G" : "5G")) format: \(sourceSize) 420v interp: \(opts.interpolate) offset: \(opts.offsetMs == 0 ? "adaptive" : "\(opts.offsetMs) ms")")
    }

    private func startRawUSB() -> (ok: Bool, reason: String) {
        clearAVSession()
        configLock.lock()
        let mw = maxWidthPref
        let fps = max(targetFpsPref, 60.0)
        configLock.unlock()
        let modeName = RawUVCCapture.desiredModeName(maxWidth: mw, fps: fps)
        let r = makeRawCaptureAndConnect(modeName: modeName)
        guard r.ok else { return (false, r.reason) }
        finishActivateRawUSB(r.raw, modeName: modeName, width: r.width, height: r.height, usbSpeed: r.usbSpeed)
        return (true, "ok")
    }

    private func handleRawUSBUnexpectedExit() {
        DispatchQueue.main.async {
            guard self.usingRawUSB, !self.switchingSource else { return }
            self.switchingSource = true
            self.rawCapture?.stop()
            self.rawCapture = nil
            self.usingRawUSB = false
            self.clearAVSession()
            self.resetCaptureAndTiming()
            Log.shared.line("raw-usb helper exited unexpectedly; attempting recovery and fallback to AVFoundation")

            DispatchQueue.global(qos: .userInitiated).async {
                RawUVCCapture.runRecoverIfInstalled()
                usleep(900_000)
                let pref = self.currentDevicePref
                var foundDev: AVCaptureDevice?
                for _ in 0..<10 {
                    if let d = preferredVideoDevice(pref) {
                        foundDev = d; break
                    }
                    usleep(200_000)
                }
                DispatchQueue.main.async {
                    self.switchingSource = false
                    if foundDev != nil && self.startAVFoundation() {
                        Log.shared.line("fell back to AVFoundation after raw-usb exit")
                        self.onStatus?(tr("USB 直读中断，改用系统采集（%@）", "Raw USB stopped. Using system capture (%@)", self.sourceSize))
                    } else {
                        Log.shared.line("capture card absent after raw-usb exit; prompting replug")
                        self.notifyStreamActive(false)
                        self.onStatus?(tr("USB 直读中断，未找到采集卡。请重新插拔。", "Raw USB stopped and no capture card found. Reconnect it."))
                        self.scheduleReconnectLoop()
                    }
                }
            }
        }
    }

    func toggleCaptureSource() {
        setRawUSBEnabled(!usingRawUSB)
    }

    func setRawUSBEnabled(_ targetRaw: Bool) {
        guard opts.file.isEmpty, !switchingSource, targetRaw != usingRawUSB else { return }
        switchingSource = true
        reconnectTimer?.invalidate(); reconnectTimer = nil
        Prefs.saveRawUSB(targetRaw)

        if targetRaw {
            onStatus?(tr("正在切换到 USB 直读…", "Switching to raw USB…"))
            clearAVSession()
            resetCaptureAndTiming()
            configLock.lock()
            let mw = maxWidthPref
            let fps = max(targetFpsPref, 60.0)
            configLock.unlock()
            let modeName = RawUVCCapture.desiredModeName(maxWidth: mw, fps: fps)
            DispatchQueue.global(qos: .userInitiated).async {
                let r = self.makeRawCaptureAndConnect(modeName: modeName)
                DispatchQueue.main.async {
                    self.switchingSource = false
                    if r.ok {
                        self.finishActivateRawUSB(r.raw, modeName: modeName, width: r.width, height: r.height, usbSpeed: r.usbSpeed)
                        self.onStatus?(tr("输入：USB 直读（%@）", "Input: raw USB (%@)", self.sourceSize))
                    } else {
                        Log.shared.line("raw-usb switch failed (\(r.reason)); staying on AVFoundation")
                        self.usingRawUSB = false
                        Prefs.saveRawUSB(false)
                        if self.startAVFoundation() {
                            self.onStatus?(tr("USB 直读未就绪，继续用系统采集（%@）", "Raw USB not ready. Staying on system capture (%@)", self.sourceSize))
                        } else {
                            self.notifyStreamActive(false)
                            self.onStatus?(tr("USB 直读未就绪，未找到采集卡。等待连接…", "Raw USB not ready and no capture card found. Waiting…"))
                            self.scheduleReconnectLoop()
                        }
                    }
                }
            }
        } else {
            onStatus?(tr("正在切换到系统采集…", "Switching to system capture…"))
            rawCapture?.stop()
            rawCapture = nil
            usingRawUSB = false
            clearAVSession()
            resetCaptureAndTiming()
            DispatchQueue.global(qos: .userInitiated).async {
                // Allow DriverKit uvcassistantextension & usbaudiod ~0.9 s to re-bind after helper releases device
                usleep(900_000)
                if preferredVideoDevice(self.currentDevicePref) == nil {
                    RawUVCCapture.runRecoverIfInstalled()
                    usleep(900_000)
                }
                DispatchQueue.main.async {
                    self.switchingSource = false
                    if self.startAVFoundation() {
                        self.onStatus?(tr("输入：系统采集（%@）", "Input: system capture (%@)", self.sourceSize))
                    } else {
                        self.notifyStreamActive(false)
                        self.onStatus?(tr("未找到采集卡，等待连接…", "No capture card. Waiting…"))
                        self.scheduleReconnectLoop()
                    }
                }
            }
        }
    }

    func restartCaptureForProbe() { restartActiveCapture(statusPrefix: "") }

    private func restartActiveCapture(statusPrefix: String) {
        guard opts.file.isEmpty, !switchingSource else { return }
        switchingSource = true
        reconnectTimer?.invalidate(); reconnectTimer = nil
        let wantRaw = usingRawUSB
        rawCapture?.stop()
        rawCapture = nil
        usingRawUSB = false
        clearAVSession()
        resetCaptureAndTiming()

        DispatchQueue.global(qos: .userInitiated).async {
            if wantRaw {
                usleep(250_000)
                self.configLock.lock()
                let mw = self.maxWidthPref
                let fps = max(self.targetFpsPref, 60.0)
                self.configLock.unlock()
                let modeName = RawUVCCapture.desiredModeName(maxWidth: mw, fps: fps)
                let r = self.makeRawCaptureAndConnect(modeName: modeName)
                DispatchQueue.main.async {
                    self.switchingSource = false
                    if r.ok {
                        self.finishActivateRawUSB(r.raw, modeName: modeName, width: r.width, height: r.height, usbSpeed: r.usbSpeed)
                        self.onStatus?(statusPrefix + tr("（USB 直读 %@）", " (raw USB %@)", self.sourceSize))
                    } else if self.startAVFoundation() {
                        self.onStatus?(statusPrefix + tr("（系统采集 %@）", " (system capture %@)", self.sourceSize))
                    } else {
                        self.notifyStreamActive(false)
                        self.onStatus?(tr("没有画面，等待设备…", "No picture. Waiting for the device…"))
                        self.scheduleReconnectLoop()
                    }
                }
            } else {
                usleep(250_000)
                DispatchQueue.main.async {
                    self.switchingSource = false
                    if self.startAVFoundation() {
                        self.onStatus?("\(statusPrefix)（\(self.deviceName) \(self.sourceSize)）")
                    } else {
                        self.notifyStreamActive(false)
                        self.onStatus?(tr("未找到所选设备，等待连接…", "Selected device not found. Waiting…"))
                        self.scheduleReconnectLoop()
                    }
                }
            }
        }
    }

    func selectVideoDevice(_ name: String) {
        guard opts.file.isEmpty, !switchingSource else {
            onStatus?(tr("正在切换输入…", "Switching input…"))
            return
        }
        configLock.lock()
        selectedDevicePref = name
        configLock.unlock()
        deviceName = name
        Prefs.saveDevice(name)
        if !name.isEmpty && usingRawUSB {
            // User explicitly chose a specific AVFoundation device: switch off raw-USB so that exact device is opened.
            Prefs.saveRawUSB(false)
            setRawUSBEnabled(false)
            return
        }
        restartActiveCapture(statusPrefix: tr("输入：", "Input: ") + (name.isEmpty ? tr("自动", "Auto") : name))
    }

    func selectMaxWidth(_ width: Int) {
        guard opts.file.isEmpty, !switchingSource else {
            onStatus?(tr("正在切换输入…", "Switching input…"))
            return
        }
        configLock.lock()
        let prev = maxWidthPref
        maxWidthPref = width
        configLock.unlock()
        Prefs.saveMaxWidth(width)
        guard prev != width else { return }
        let label = width == 0 ? "4K" : (width <= 1920 ? "1080p" : "2K")
        restartActiveCapture(statusPrefix: tr("分辨率：", "Resolution: ") + label)
    }

    func setAudioEnabled(_ enabled: Bool) {
        configLock.lock()
        let hadAudioObj = (audio != nil)
        audioModePref = enabled ? "auto" : ""
        audioVolumePref = enabled ? 1.0 : 0.0
        let gain = audioGainDbPref
        configLock.unlock()
        Prefs.saveAudioEnabled(enabled)
        if enabled {
            if hadAudioObj {
                audio?.updateLevel(gainDb: gain, volume: 1.0)
                onStatus?(tr("声音：", "Audio: ") + "+\(Int(gain)) dB")
            } else {
                restartActiveCapture(statusPrefix: tr("声音：开", "Audio: on"))
            }
        } else {
            audio?.updateLevel(gainDb: gain, volume: 0.0)
            onStatus?(tr("声音：关", "Audio: off"))
        }
    }

    func setAudioGainDb(_ db: Double) {
        configLock.lock()
        audioGainDbPref = db
        if audioModePref.isEmpty { audioModePref = "auto" }
        audioVolumePref = 1.0
        let hadAudioObj = (audio != nil)
        configLock.unlock()
        Prefs.saveAudioEnabled(true)
        Prefs.saveAudioGainDb(db)
        if hadAudioObj {
            audio?.updateLevel(gainDb: db, volume: 1.0)
            onStatus?(tr("音量：", "Volume: ") + "+\(Int(db)) dB")
        } else {
            restartActiveCapture(statusPrefix: tr("音量：", "Volume: ") + "+\(Int(db)) dB")
        }
    }

    func startWaitingForDevice() {
        scheduleReconnectLoop()
    }

    private let stopLock = NSLock()
    private var stopRequested = false
    private var isStopping: Bool { stopLock.lock(); defer { stopLock.unlock() }; return stopRequested }

    /// Stops every frame source and waits for the frame in flight, so exit() does not tear down state another thread
    /// still uses. False when a frame is still in the engine after the wait.
    @discardableResult
    func shutdown() -> Bool {
        stopLock.lock(); stopRequested = true; stopLock.unlock()
        reconnectTimer?.invalidate(); reconnectTimer = nil
        rawCapture?.stop(); rawCapture = nil
        clearAVSession()
        let drained = DispatchSemaphore(value: 0)
        queue.async { drained.signal() }
        if drained.wait(timeout: .now() + 5) == .timedOut { Log.shared.line("shutdown: frame queue still busy after 5 s"); return false }
        return true
    }

    func start() -> Bool {
        if usingRawUSB {
            let res = startRawUSB()
            if res.ok { return true }
            Log.shared.line("raw-usb unavailable (\(res.reason)); falling back to AVFoundation")
            usingRawUSB = false
            if startAVFoundation() {
                DispatchQueue.main.async { self.onStatus?(tr("USB 直读未就绪，改用系统采集（%@）", "Raw USB not ready. Using system capture (%@)", self.sourceSize)) }
                return true
            }
            notifyStreamActive(false)
            return false
        }
        let ok = startAVFoundation()
        if !ok { notifyStreamActive(false) }
        return ok
    }

    private func startAVFoundation() -> Bool {
        configLock.lock()
        let devPref = selectedDevicePref
        let mw = maxWidthPref
        let wantFps = targetFpsPref
        configLock.unlock()
        if let target = WindowCapture.target(fromPref: devPref) { return startWindow(target) }
        let lookupName = !devPref.isEmpty ? devPref : ""
        guard let dev = preferredVideoDevice(lookupName) else {
            // Auto, and no card: away from home, PS Remote Play is the picture.
            if devPref.isEmpty && WindowCapture.isAvailable(WindowCapture.remotePlay) { return startWindow(WindowCapture.remotePlay) }
            Log.shared.line("no matching video device; have: \(videoDevices().map(\.localizedName))")
            return false
        }
        deviceName = dev.localizedName
        // Highest 16:9 resolution that offers the requested fps (or ~30 fps fallback); among equals prefer
        // NV12, then other uncompressed formats, and MJPEG last.
        func supportsFps(_ f: AVCaptureDevice.Format, _ fps: Double) -> Bool {
            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps + 0.01 && $0.maxFrameRate >= fps - 0.1 }
        }
        func sub(_ f: AVCaptureDevice.Format) -> String { fourCC(CMFormatDescriptionGetMediaSubType(f.formatDescription)).lowercased() }
        func isMJPEG(_ f: AVCaptureDevice.Format) -> Bool { sub(f).contains("jp") || sub(f) == "dmb1" }
        let sized = dev.formats.filter { mw == 0 || Int(CMVideoFormatDescriptionGetDimensions($0.formatDescription).width) <= mw }
        var lockTargetFps = wantFps
        var candidates = sized.filter { supportsFps($0, wantFps) }
        if candidates.isEmpty {
            lockTargetFps = 30.0
            candidates = sized.filter { supportsFps($0, 30.0) }
        }
        if candidates.isEmpty {
            candidates = sized.filter { f in f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29.9 } }
        }
        func score(_ f: AVCaptureDevice.Format) -> Int {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let wide = abs(Double(d.width) / Double(d.height) - 16.0 / 9.0) < 0.02
            let kind = isMJPEG(f) ? 0 : (["420v", "420f"].contains(sub(f)) ? 3 : (["2vuy", "yuvs", "yuy2"].contains(sub(f)) ? 2 : 1))
            // The system hands MJPEG formats over already decoded (they look like 420v), so the only
            // way to tell them apart is that they reach higher frame rates than the raw ones.
            let top = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            let fast = opts.preferCompressed ? min(Int(top), 999) : 0
            return (wide ? 1_000_000_000 : 0) + Int(d.width) * Int(d.height) * 4 + kind + fast
        }
        guard let format = candidates.max(by: { score($0) < score($1) }) else {
            Log.shared.line("device has no >=30 fps format"); return false
        }
        if isMJPEG(format) { Log.shared.line("warning: this size is only offered as MJPEG (compressed); expect extra delay. Try --max-width 1920 for an uncompressed format.") }
        func matchingRange(_ f: AVCaptureDevice.Format, _ fps: Double) -> AVFrameRateRange? {
            f.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= fps + 0.01 && $0.maxFrameRate >= fps - 0.1 })
                ?? f.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= 30.01 && $0.maxFrameRate >= 29.9 })
        }
        do {
            let input = try AVCaptureDeviceInput(device: dev)
            session.beginConfiguration()
            for old in session.inputs { session.removeInput(old) }      // clean slate when reconnecting
            for old in session.outputs { session.removeOutput(old) }
            guard session.canAddInput(input) else { session.commitConfiguration(); return false }
            session.addInput(input)
            try dev.lockForConfiguration()
            dev.activeFormat = format
            if let r = matchingRange(format, lockTargetFps) {
                // Capture cards report fixed-point ranges (e.g. 1000000/30000030); anything but the
                // range's own duration throws. Only a real span (e.g. 1–60) takes a plain 1/fps.
                let fixed = r.maxFrameRate - r.minFrameRate < 0.5
                let chosenFps = (r.minFrameRate <= lockTargetFps + 0.01 && r.maxFrameRate >= lockTargetFps - 0.1) ? lockTargetFps : 30.0
                let dur = fixed ? r.minFrameDuration : CMTime(value: 1, timescale: Int32(chosenFps))
                dev.activeVideoMinFrameDuration = dur
                dev.activeVideoMaxFrameDuration = dur
            } else {
                Log.shared.line("warning: could not lock target fps on this format; source may run at default rate")
            }
            dev.unlockForConfiguration()
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                 kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: captureQueue)
            guard session.canAddOutput(out) else { session.commitConfiguration(); return false }
            session.addOutput(out)
            attachCaptureAudio(to: session, videoName: dev.localizedName, videoModelID: dev.modelID)
            session.commitConfiguration()
        } catch {
            Log.shared.line("capture setup failed: \(error.localizedDescription)"); return false
        }
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        sourceSize = "\(d.width)x\(d.height)"
        Log.shared.line("device: \(dev.localizedName) format: \(sourceSize) \(fourCC(CMFormatDescriptionGetMediaSubType(format.formatDescription))) interp: \(opts.interpolate) offset: \(opts.offsetMs == 0 ? "adaptive" : "\(opts.offsetMs) ms")")

        setupDisplayAndInterpolators(width: Int(d.width), height: Int(d.height))
        NotificationCenter.default.removeObserver(self)
        NotificationCenter.default.addObserver(self, selector: #selector(deviceLost(_:)), name: .AVCaptureDeviceWasDisconnected, object: dev)
        NotificationCenter.default.addObserver(self, selector: #selector(deviceLost(_:)), name: .AVCaptureSessionRuntimeError, object: session)
        session.startRunning()
        // The session can reset the device's frame rate when it commits/starts (some HDMI capture cards
        // fall back to their 25 fps range), so re-apply the frame rate lock once running.
        if let r = matchingRange(format, lockTargetFps),
           (try? dev.lockForConfiguration()) != nil {
            if dev.activeFormat != format { dev.activeFormat = format }
            let chosenFps = (r.minFrameRate <= lockTargetFps + 0.01 && r.maxFrameRate >= lockTargetFps - 0.1) ? lockTargetFps : 30.0
            let dur = r.maxFrameRate - r.minFrameRate < 0.5 ? r.minFrameDuration : CMTime(value: 1, timescale: Int32(chosenFps))
            dev.activeVideoMinFrameDuration = dur
            dev.activeVideoMaxFrameDuration = dur
            dev.unlockForConfiguration()
        }
        let actualSec = dev.activeVideoMinFrameDuration.seconds
        let actualFps = (actualSec > 0 && actualSec.isFinite) ? (1.0 / actualSec) : lockTargetFps
        setActiveSourceFps(actualFps)
        notifyStreamActive(true)
        Log.shared.line("frame rate locked after start: \(String(format: "%.2f", actualFps)) fps")
        return true
    }

    private func startWindow(_ target: String) -> Bool {
        clearAVSession()
        let wc = WindowCapture(deliveryQueue: captureQueue)
        wc.onFrame = { [weak self] pb, pts, arrival in self?.deliverFrame(pb, pts: pts, arrival: arrival) }
        wc.onStop = { [weak self] why in
            DispatchQueue.main.async {
                guard let self, self.windowCapture === wc else { return }
                Log.shared.line("window source stopped: \(why)")
                self.windowCapture?.stop(); self.windowCapture = nil
                self.notifyStreamActive(false)
                self.onStatus?(tr("Remote Play 窗口已关闭，等待…", "Remote Play window closed. Waiting…"))
                self.scheduleReconnectLoop()
            }
        }
        if let why = wc.start(target: target) {
            Log.shared.line("window source \(target) unavailable: \(why)")
            if why.hasPrefix("no permission") && !screenAccessAsked {
                screenAccessAsked = true    // the reconnect loop retries every 1.5 s: open System Settings once
                DispatchQueue.main.async {
                    self.onStatus?(tr("需要屏幕录制权限：在系统设置里允许 Macap，再重新打开", "Macap needs Screen Recording access. Allow it in System Settings, then reopen Macap"))
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
            }
            return false
        }
        windowCapture = wc
        deviceName = wc.appName
        sourceSize = "\(wc.width)x\(wc.height)"
        setActiveSourceFps(60)
        Log.shared.line("device: \(wc.appName) window (ScreenCaptureKit, picture \(wc.crop) pt) format: \(sourceSize) 420v interp: \(opts.interpolate)")
        setupDisplayAndInterpolators(width: wc.width, height: wc.height)
        notifyStreamActive(true)
        return true
    }

    /// Something to start from: a capture device, or the window the preference names (Auto: Remote Play).
    private func sourceAvailable(_ pref: String) -> Bool {
        if let target = WindowCapture.target(fromPref: pref) { return WindowCapture.isAvailable(target) }
        return preferredVideoDevice(pref) != nil || (pref.isEmpty && WindowCapture.isAvailable(WindowCapture.remotePlay))
    }

    private func scheduleReconnectLoop() {
        guard reconnectTimer == nil else { return }
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let wantRaw = Prefs.enabled ? (UserDefaults.standard.object(forKey: "pref.rawUSB") as? Bool ?? self.usingRawUSB) : self.usingRawUSB
            let pref = self.currentDevicePref
            guard self.sourceAvailable(pref) else { return }
            t.invalidate(); self.reconnectTimer = nil
            self.resetCaptureAndTiming()
            if wantRaw && pref.isEmpty && preferredVideoDevice("") != nil { self.usingRawUSB = true }
            if self.start() {
                Log.shared.line("reconnected")
                self.onStatus?(tr("已连接（%@）", "Connected (%@)", self.sourceSize))
            } else {
                self.scheduleReconnectLoop()
            }
        }
    }

    /// The card was unplugged, or the console changed its signal: wait and reconnect.
    @objc private func deviceLost(_ note: Notification) {
        DispatchQueue.main.async {
            guard !self.usingRawUSB, !self.switchingSource, self.reconnectTimer == nil else { return }
            Log.shared.line("capture device lost (\(note.name.rawValue)); waiting to reconnect")
            self.notifyStreamActive(false)
            self.onStatus?(tr("采集卡已断开，等待重连…", "Capture card disconnected. Waiting…"))
            self.session.stopRunning()
            self.scheduleReconnectLoop()
        }
    }

    private func resetCaptureAndTiming() {
        captureQueue.sync {
            self.lastRaw = nil
            self.lastSeenPTS = .invalid
            self.lastKeptPTS = .invalid
            self.arrivalGaps.removeAll(); self.cardDeliversHalf = false
            self.recentDiffs.removeAll()
            self.capIndex = 0
            self.pickParity = 0
            self.parityVotes = 0
            self.contentUsed = false
            self.tentative = false
            self.repeatRun = 0
        }
        queue.sync {
            self.resetTiming()
        }
    }

    private func resetTiming() {
        prevScaled = nil; prevTiles = nil; prevPTS = .invalid
        scheduler.reset(); trace?.add(TraceRow(kind: .reset))
        fastSourceNoted = false
    }

    /// Switch mode while running (number keys or menu). Applied at the next frame, on the processing thread.
    func setMode(_ m: Mode) {
        if m == .single || m.isTiled {
            if #unavailable(macOS 26.0) {
                DispatchQueue.main.async { self.onStatus?(tr("系统补帧需要 macOS 26", "System modes need macOS 26")) }
                return
            }
        }
        Prefs.saveMode(m.rawValue)
        modeLock.lock(); pendingMode = m; modeLock.unlock()
    }
    private let modeLock = NSLock()
    private var pendingMode: Mode?
    /// The mode the user asked for; `mode` catches up at the next frame.
    var requestedMode: Mode { modeLock.lock(); defer { modeLock.unlock() }; return pendingMode ?? mode }
    let upscaler = SpatialUpscaler(mode: opts.upscale)
    private let targetLock = NSLock()
    private var layerPx = (w: 0, h: 0)

    /// Main thread, after every change of the layer's size or scale; the frame queue reads it to size the upscale.
    func updateDisplayTarget() {
        let b = layer.bounds.size, s = layer.contentsScale
        targetLock.lock(); layerPx = (Int(b.width * s), Int(b.height * s)); targetLock.unlock()
    }

    private func upscaled(_ pb: CVPixelBuffer) -> CVPixelBuffer {
        targetLock.lock(); let px = layerPx; targetLock.unlock()
        let w = Double(CVPixelBufferGetWidth(pb)), h = Double(CVPixelBufferGetHeight(pb))
        guard px.w > 0, px.h > 0, w > 0, h > 0 else { return pb }
        let k = min(Double(px.w) / w, Double(px.h) / h)
        let even = { (v: Double) in Int((v / 2).rounded()) * 2 }
        return upscaler.upscale(pb, to: (even(w * k), even(h * k))) ?? pb
    }

    func toggleUpscale() {
        let m: UpscaleMode = upscaler.mode == .off ? .metalfx : .off
        upscaler.mode = m
        Prefs.saveUpscale(m)
        Log.shared.line("upscale: \(m.rawValue)")
        DispatchQueue.main.async { self.onStatus?("MetalFX: " + (m == .off ? tr("关", "Off") : tr("开", "On")) + "\u{3000}\u{3000}" + tr("按 X 切换", "Press X to switch")) }
    }

    private func applyPendingMode() {
        modeLock.lock(); let m = pendingMode; pendingMode = nil; modeLock.unlock()
        guard let m, m != mode else { return }
        mode = m
        resetTiming()
        ensureInterpolators()
        Log.shared.line("mode: \(m.rawValue) \(m.title)")
        let text = tr("补帧：", "Interpolation: ") + m.title + "\u{3000}\u{3000}" + tr("按 1–5 切换", "Press 1–5 to switch")
        DispatchQueue.main.async { self.onStatus?(text) }
    }

    func applyRecommendedPreset(mode targetMode: Mode, maxWidth targetWidth: Int) {
        setMode(targetMode)
        configLock.lock()
        let prevW = maxWidthPref
        maxWidthPref = targetWidth
        configLock.unlock()
        Prefs.saveMaxWidth(targetWidth)
        let resLabel = targetWidth == 0 ? "4K" : (targetWidth <= 1920 ? "1080p" : "2K")
        let text = tr("已应用：", "Applied: ") + "\(resLabel) + \(targetMode.title)"
        if prevW != targetWidth { restartActiveCapture(statusPrefix: text) } else { onStatus?(text) }
    }

    private func deliverFrame(_ pb: CVPixelBuffer, pts: CMTime, arrival: CMTime) {
        benchLock.lock(); let paused = _benchmarkPaused; benchLock.unlock()
        if paused { return }
        guard acceptFrame(pb, pts: pts) else { return }
        pendingLock.lock()
        if pendingFrames >= 2 { busySkips += 1; pendingLock.unlock(); return }      // processing is behind: skip rather than queue up delay
        pendingFrames += 1
        pendingLock.unlock()
        queue.async {
            let t0 = hostNow()
            defer { let took = ms(CMTimeSubtract(hostNow(), t0)); if took > 100 { Log.shared.line(String(format: "slow frame: %.0f ms total, waited %.0f ms in queue", took, ms(CMTimeSubtract(t0, arrival)))) } }
            self.handle(pb, pts: pts, arrival: arrival)
            self.pendingLock.lock(); self.pendingFrames -= 1; self.pendingLock.unlock()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let arrival = hostNow()
        // Capture timestamps are on the session clock; express them on the host clock.
        var pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if let clock = session.synchronizationClock { pts = CMSyncConvertTime(pts, from: clock, to: hostClock) }
        deliverFrame(pb, pts: pts, arrival: arrival)
    }

    /// File simulation: decode a video and hand frames over on a steady ~30 fps clock,
    /// as a capture device would. Decode happens ahead of time so it is not counted.
    func startFile(_ path: String) -> Bool {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else {
            Log.shared.line("cannot open \(path)"); return false
        }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { Log.shared.line("reader failed"); return false }
        fileReader = reader
        setActiveSourceFps(30.0)
        let fps = Double(track.nominalFrameRate)
        let step = max(1, Int((fps / 30.0).rounded()))   // 60 fps file -> every 2nd frame
        let size = track.naturalSize
        sourceSize = "\(Int(size.width))x\(Int(size.height))"
        Log.shared.line("file: \((path as NSString).lastPathComponent) \(sourceSize) \(fps) fps, feeding every \(step) frame(s) interp: \(opts.interpolate)")
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: hostClock, timebaseOut: &tb)
        if let tb { CMTimebaseSetTime(tb, time: hostNow()); CMTimebaseSetRate(tb, rate: 1); layer.controlTimebase = tb }
        layer.videoGravity = .resizeAspect
        sourceW = Int(size.width); sourceH = Int(size.height)
        prepareInterpolators(width: sourceW, height: sourceH)
        let interval = Double(step) / fps
        let feeder = DispatchQueue(label: "file.decode", qos: .userInitiated)
        let ready = DispatchSemaphore(value: 0)
        var pending: [CVPixelBuffer] = []
        let lock = NSLock()
        feeder.async {   // decode ahead, keep a small backlog
            var n = 0
            var more = true
            while more {
                autoreleasepool {
                    guard let sb = out.copyNextSampleBuffer() else { more = false; return }
                    n += 1
                    guard n % step == 0, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
                    while true { lock.lock(); let c = pending.count; lock.unlock(); if c < 3 { break }; usleep(2000) }
                    lock.lock(); pending.append(pb); lock.unlock()
                    ready.signal()
                }
            }
            usleep(400_000)   // let the last frames reach the screen
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        feedingFile = true
        queue.async {
            var next = CMTimeGetSeconds(hostNow()) + 0.5
            while !self.isStopping {
                if ready.wait(timeout: .now() + 0.2) == .timedOut { continue }
                lock.lock(); let pb = pending.removeFirst(); lock.unlock()
                let wait = next - CMTimeGetSeconds(hostNow())
                if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
                else if wait < -0.1 { next = CMTimeGetSeconds(hostNow()) }   // after a stall, resume the cadence instead of bursting
                autoreleasepool {
                    // A real card stamps the capture time, so a slow previous frame does not stretch the gap
                    // between pictures. Stamping `now` let one slow frame look like a held picture, which made
                    // the next frame slower still.
                    let pts = CMTime(seconds: next, preferredTimescale: 1_000_000_000)
                    self.fileFrameLock.lock()
                    self.benchLock.lock(); let paused = self._benchmarkPaused; self.benchLock.unlock()
                    if !paused { self.handle(pb, pts: pts, arrival: hostNow()) }
                    self.fileFrameLock.unlock()
                }
                next += interval
            }
        }
        notifyStreamActive(true)   // behave like a live device: the control card hides over video, so file benchmarks match real play
        return true
    }

    /// Create the interpolation sessions before the first frame, so start-up does not stall the stream.
    private func prepareInterpolators(width: Int, height: Int) {
        if sourceW != 0 && (sourceW != width || sourceH != height) {
            interp = nil; tiled = nil; tiledFailed = false
        }
        sourceW = width; sourceH = height
        ensureInterpolators()
    }

    /// Make sure the sessions needed by the current mode exist.
    private var dumpSeen = 0
    private func ensureInterpolators() {
        if mode.isTiled && tiledMode != mode { tiled = nil; tiledFailed = false; prevTiles = nil }
        if mode.isTiled && tiled == nil && !tiledFailed {
            tiledMode = mode
            let grid = mode.grid
            tiled = TiledInterpolator(grid)
            if tiled == nil { tiledFailed = true; Log.shared.line("tile mode unavailable, using single pass") }
            else { Log.shared.line("tile mode: \(grid.cols)x\(grid.rows) of \(grid.tileW)x\(grid.tileH) -> \(grid.workW)x\(grid.workH), originals \(opts.origNative ? "native" : "work size")") }
        }
        if (mode == .single || (mode.isTiled && tiledFailed)) && interp == nil && sourceW > 0 {
            interp = Interpolator(sourceWidth: sourceW, sourceHeight: sourceH)
            if let i = interp { Log.shared.line("interp size: \(i.width)x\(i.height)") } else { Log.shared.line("interpolation unavailable, passing frames through") }
        }
    }

    /// True when frames should simply be shown as they arrive.
    private var passing: Bool {
        if mode == .pass { return true }
        if mode.isTiled && tiled != nil && !tiledFailed { return false }
        return interp == nil
    }

    /// Hand a frame to the display layer. Presentation times never go backwards or collide.
    @discardableResult
    private func enqueue(_ pb: CVPixelBuffer, at time: CMTime) -> CMTime {
        var t = time
        if lastEnqueued.isValid {
            let floor = CMTimeAdd(lastEnqueued, CMTime(value: 4, timescale: 1000))
            if t < floor { t = floor }
        }
        if layer.status == .failed { layer.flush() }
        if noDisplayDebug { lastEnqueued = t; return t }     // diagnosis only (CI_NO_DISPLAY=1): how much does putting pictures on screen slow the GPU model down?
        if let sb = makeSample(upscaled(pb), pts: t) { layer.enqueue(sb) }
        lastEnqueued = t
        return t
    }

    // --- 60 fps capture carrying a 30 fps game: every picture arrives twice. ---
    private var lastRaw: CVPixelBuffer?
    private var recentDiffs: [Double] = []      // frame-to-frame differences of the last two seconds
    private var lastSeenPTS = CMTime.invalid, lastKeptPTS = CMTime.invalid, lastKeptWasRepeat = false
    private var arrivalGaps: [Double] = [], cardDeliversHalf = false
    private(set) var contentIs60 = false

    /// Sparse luma comparison: true when this frame is the same picture as the previous one.
    private func differenceFromPrevious(_ pb: CVPixelBuffer) -> Double {
        defer { lastRaw = pb }
        guard let prev = lastRaw, CVPixelBufferGetWidth(prev) == CVPixelBufferGetWidth(pb),
              CVPixelBufferGetHeight(prev) == CVPixelBufferGetHeight(pb) else { return 99 }
        CVPixelBufferLockBaseAddress(pb, .readOnly); CVPixelBufferLockBaseAddress(prev, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly); CVPixelBufferUnlockBaseAddress(prev, .readOnly) }
        guard let a = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let b = CVPixelBufferGetBaseAddressOfPlane(prev, 0) else { return 99 }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let ra = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), rb = CVPixelBufferGetBytesPerRowOfPlane(prev, 0)
        let pa = a.assumingMemoryBound(to: UInt8.self), pbb = b.assumingMemoryBound(to: UInt8.self)
        var sum = 0, n = 0
        var y = 8
        while y < h {
            var x = 8
            while x < w { sum += abs(Int(pa[y * ra + x]) - Int(pbb[y * rb + x])); n += 1; x += 16 }
            y += 16
        }
        let d = n > 0 ? Double(sum) / Double(n) : 99
        diffLog.append(d); if diffLog.count >= 120 {
            let v = diffLog.sorted(); diffLog.removeAll()
            Log.shared.line(String(format: "   frame-to-frame difference over 2 s: p10 %.3f p25 %.3f p50 %.3f p75 %.3f p90 %.3f", v[12], v[30], v[60], v[90], v[108]))
        }
        return d
    }
    private var diffLog: [Double] = []
    private let seenLock = NSLock()
    private var capIndex = 0, pickParity = 0, parityVotes = 0
    private var contentUsed = false, tentative = false, repeatRun = 0
    private var parityChange = [0.0, 0.0]         // recent picture change seen on even / odd capture frames
    private(set) var paritySwitches = 0
    private var noiseFloor = 0.0, sceneRef = 0.0, maxSinceKept = 99.0
    private var newPictures = 0                    // 60 Hz signal: frames that are not a copy of the one before (under seenLock)
    private var pickGaps = [0, 0, 0, 0], samePictureAgain = 0

    /// Runs on the light capture queue for every delivered frame; decides whether the frame is processed.
    /// Keeping this off the processing queue matters: a 60 fps device must never wait for a generated frame.
    private func acceptFrame(_ pb: CVPixelBuffer, pts: CMTime) -> Bool {
        if currentActiveSourceFps() >= 50 {
            // Frames can go missing while a generated frame is being computed, so only neighbours
            // one 60 Hz step apart say anything about repeats.
            let seenGap = lastSeenPTS.isValid ? ms(CMTimeSubtract(pts, lastSeenPTS)) : -1
            lastSeenPTS = pts
            if seenGap > 60 || (seenGap < 0 && seenGap != -1) { Log.shared.line(String(format: "capture gap: %.0f ms between delivered frames", seenGap)) }
            // After a reopen the Elgato 4K X sometimes delivers only every other frame although 60 fps was set (probe,
            // 2026-11-30: 5 of 8 reopens). Picking one of two copies then keeps every fourth frame: 15 fps. Take every
            // frame while the cadence says 30.
            if seenGap > 5 && seenGap < 60 { arrivalGaps.append(seenGap); if arrivalGaps.count > 30 { arrivalGaps.removeFirst() } }
            let half = arrivalGaps.count >= 20 && percentile(arrivalGaps, 0.5) > 25
            if half != cardDeliversHalf {
                cardDeliversHalf = half
                Log.shared.line(half ? "capture: the card delivers about 30 fps although 60 was set; taking every frame" : "capture: the card delivers 60 fps again")
            }
            if cardDeliversHalf { return true }
            let d = differenceFromPrevious(pb)
            let neighbour = seenGap > 5 && seenGap < 22          // previous frame really was the one before
            // A 30 fps game on a 60 Hz signal sends each picture twice; Passthrough shows both, so count the new ones.
            if !(neighbour && d < max(0.003, 1.6 * noiseFloor)) { seenLock.lock(); newPictures += 1; seenLock.unlock() }
            var isRepeat = false, known = false
            if neighbour {
                recentDiffs.append(d); if recentDiffs.count > 120 { recentDiffs.removeFirst() }
                // A repeat differs from its original by nothing, or by a little noise (4K capture).
                // Anything clearly below the typical change of the last two seconds counts as one.
                // Reference = upper quartile: with half the frames being repeats the median sits right
                // on the edge between the two groups and would make the verdict flip constantly.
                let sortedD = recentDiffs.sorted()
                let ref = sortedD[sortedD.count * 3 / 4]
                // At least a quarter of the frames are repeats (half at 60 fps capture, three quarters at 120), so the
                // lower quartile sits inside the repeats: 0 on cards whose repeats are bit-identical, the card's own
                // compression noise on cards that re-encode every frame (some MJPEG capture cards: about 0.11).
                if sortedD.count >= 60 { noiseFloor = sortedD[sortedD.count / 4]; sceneRef = ref }
                let limit = max(0.9, 0.6 * ref)        // repeats measured at up to ~40% of a real change (noisy 4K scenes)
                isRepeat = d < limit; known = true
                if recentDiffs.count >= 90 {
                    let share = Double(recentDiffs.filter { $0 < limit }.count) / Double(recentDiffs.count)
                    // Wide gap between the two verdicts so the mode cannot flip back and forth.
                    let now60 = share < 0.12 ? true : (share > 0.30 ? false : contentIs60)
                    if now60 != contentIs60 {
                        contentIs60 = now60
                        Log.shared.line(String(format: "game content is ~%d fps (repeated frames %.0f%%)", now60 ? 60 : 30, share * 100))
                        if mode != .pass && opts.autoPass { queue.async { self.resetTiming() }; let t = now60 ? tr("画面已是 60 帧，自动直通", "The game runs at 60 fps. Passthrough on") : tr("画面是 30 帧，开始补帧", "The game runs at 30 fps. Interpolating"); DispatchQueue.main.async { self.onStatus?(t) } }
                    }
                }
            } else { recentDiffs.removeAll() }
            if mode != .pass && !(opts.autoPass && contentIs60) {
                // Use the first copy of each picture (it is 16.7 ms fresher). While the picture stands
                // still nothing tells the copies apart, so simply keep every other frame.
                let keptGap = lastKeptPTS.isValid ? ms(CMTimeSubtract(pts, lastKeptPTS)) : 1000
                var keep: Bool
                if opts.legacyPick {
                    if keptGap < 0 || keptGap > 60 { keep = true }
                    else if known && !isRepeat { keep = keptGap >= 25 || lastKeptWasRepeat }
                    else if known { keep = keptGap >= 31 }                 // a repeat: only on the 30 fps cadence (still picture, or its original was missed)
                    else { keep = keptGap >= 25 }
                } else {
                    // Judging every frame on its own ("is this a repeat?") goes wrong in dark or slow scenes, and each
                    // wrong verdict shifts the 30 fps cadence by one capture frame: two pictures 16.7 ms apart, then
                    // none for 50 ms (seen in a real game as "in 30.4-31.2 fps" and as flicker on the glass).
                    // Instead: number the capture frames, take every other one, and move to the other half only
                    // when the evidence has pointed there for a while.
                    capIndex += seenGap > 5 ? max(1, Int((seenGap / 16.6667).rounded())) : 1
                    maxSinceKept = neighbour ? max(maxSinceKept, d) : 99
                    let par = capIndex & 1
                    if neighbour { parityChange[par] = parityChange[par] * 0.9 + d; parityChange[1 - par] *= 0.9 }
                    if opts.votePick {
                        let other = 1 - pickParity
                        if parityChange[other] > 1.6 * parityChange[pickParity] + 0.3 { parityVotes += 1 } else { parityVotes = 0 }
                        if parityVotes >= 10 { pickParity = other; parityVotes = 0; paritySwitches += 1 }
                        keep = par == pickParity || keptGap < 0 || keptGap > 60
                    } else {
                        // Third version. With 60 fps capture a repeated picture is bit-identical to the one before
                        // (difference exactly 0), so "repeat" needs no guessing: the earlier limits (0.9, or a share
                        // of the recent average) called slow real pictures repeats. Stay on one half; when the frame
                        // due now repeats a picture already used (the console held it for three capture frames),
                        // skip it and take the very next frame if that one is new: one 50 ms step, nothing lost,
                        // instead of a repeated picture, several stale ones and a 50 ms hole.
                        let repeatLimit = opts.exactRepeat ? 0.003 : max(0.003, 1.6 * noiseFloor)
                        let repeated = neighbour && d < repeatLimit
                        repeatRun = repeated ? repeatRun + 1 : 0
                        if !repeated { contentUsed = false }
                        if keptGap < 0 || keptGap > 60 { keep = true; tentative = false }
                        else if tentative {
                            tentative = false
                            if repeated { pickParity = 1 - pickParity; keep = false }     // nothing new after all: back to the old half
                            else { keep = true; paritySwitches += 1 }
                        }
                        else if par == pickParity {
                            // repeatRun > 2: the picture stands still (or the game stalled); just keep the cadence.
                            if repeated && contentUsed && repeatRun <= 2 { pickParity = 1 - par; tentative = true; keep = false } else { keep = true }
                        }
                        else { keep = false }
                    }
                    if keep && keptGap >= 0 && keptGap < 25 { keep = false }      // never two pictures one capture frame apart
                    if keep {
                        contentUsed = true
                        // Diagnostics: the rhythm of the pictures taken, and how often a picture already taken came again.
                        let lim = max(0.003, 1.6 * noiseFloor)
                        seenLock.lock()
                        if keptGap >= 0 && keptGap < 100 { pickGaps[keptGap < 29.5 ? 0 : (keptGap < 37.5 ? 1 : (keptGap < 46 ? 2 : 3))] += 1 }
                        if maxSinceKept < lim && sceneRef > 3 * lim + 0.2 { samePictureAgain += 1 }
                        seenLock.unlock()
                        maxSinceKept = 0
                    }
                }
                if !keep { return false }
                lastKeptPTS = pts
                lastKeptWasRepeat = known && isRepeat
            }
        }
        return true
    }

    private func handle(_ pb: CVPixelBuffer, pts: CMTime, arrival: CMTime) {
        if isStopping { return }
        applyPendingMode()
        frames += 1
        deliveryMs.append(ms(CMTimeSubtract(arrival, pts)))

        // A source that already runs at ~60 fps needs no generated frames on a 60 Hz screen.
        let srcGap = prevPTS.isValid ? ms(CMTimeSubtract(pts, prevPTS)) : -1
        vsLock.lock(); let screenPeriod = vsPeriod; vsLock.unlock()
        let fastSource = mode != .pass && screenPeriod > 0.015
            && (currentActiveSourceFps() >= 50 ? (opts.autoPass && contentIs60) : scheduler.looksLike60)
        if fastSource && !fastSourceNoted {
            fastSourceNoted = true
            Log.shared.line("source is already ~60 fps on a 60 Hz screen: passing through")
            DispatchQueue.main.async { self.onStatus?(tr("画面已是 60 帧，自动直通", "The game runs at 60 fps. Passthrough on")) }
        }
        if passing || fastSource {
            scheduler.observeGap(srcGap)
            if let trace {
                var row = TraceRow(kind: .pass)
                row.frame = FrameIn(pts: CMTimeGetSeconds(pts), sched: CMTimeGetSeconds(hostNow()), gapMs: srcGap, big: false)
                row.arrival = CMTimeGetSeconds(arrival); row.mode = "\(mode)"
                trace.add(row)
            }
            prevPTS = pts
            audio?.setDelay(0)                          // picture is not held, so neither is the sound
            // Pass-through: no waiting at all, show the frame as soon as it arrives.
            if layer.status == .failed { layer.flush() }
            if let sb = makeSample(upscaled(pb), pts: arrival) {
                if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
                    let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
                    CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                         Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                }
                layer.enqueue(sb)
            }
            procMs.append(ms(CMTimeSubtract(hostNow(), arrival)))
            collector.observe(pb, pts: pts, gapMs: srcGap, mode: mode)
            report()
            return
        }

        // When the original and the generated picture go on screen: see Scheduler.
        let gapMs = prevPTS.isValid ? ms(CMTimeSubtract(pts, prevPTS)) : -1
        let frameIn = FrameIn(pts: CMTimeGetSeconds(pts), sched: CMTimeGetSeconds(hostNow()), gapMs: gapMs,
                              big: sourceW > 2600 && !(mode.isTiled && !opts.origNative))
        vsLock.lock(); let grid = Vsync(target: vsTarget, period: vsPeriod); vsLock.unlock()
        let plan = scheduler.plan(frameIn, vsync: grid)
        let consecutive = plan.consecutive
        let midTime = CMTime(seconds: plan.mid, preferredTimescale: 1_000_000_000)
        let origTime = CMTime(seconds: plan.orig, preferredTimescale: 1_000_000_000)
        holdMs.append(plan.holdMs)
        audio?.setDelay(plan.audioDelayMs)

        var mid: CVPixelBuffer?
        var shown: CVPixelBuffer = pb                  // what represents this original on screen
        var work: CVPixelBuffer?
        let t0 = hostNow()
        if mode.isTiled, let tiled, !tiledFailed {
            if let w = tiled.work(from: pb), let tiles = tiled.crop(w) {
                work = w
                if !opts.origNative { shown = w }
                if consecutive, let prev = prevTiles {
                    let t0 = hostNow()
                    mid = tiled.midpoint(previous: prev, current: tiles, previousPTS: prevPTS, currentPTS: pts, like: w)
                    let took = ms(CMTimeSubtract(hostNow(), t0))
                    if took > 100 { Log.shared.line(String(format: "slow interp: %.0f ms (frame gap %.1f ms)", took, ms(CMTimeSubtract(pts, prevPTS)))) }
                    if mid == nil { failed += 1 }
                }
                prevTiles = tiles
            } else { failed += 1; prevTiles = nil }
        } else if let interp {
            if let scaled = interp.prepare(pb) {
                if consecutive, let prev = prevScaled {
                    mid = interp.midpoint(previous: prev, current: scaled, previousPTS: prevPTS, currentPTS: pts)
                    if mid == nil { failed += 1 }
                }
                prevScaled = scaled
            } else { failed += 1; prevScaled = nil }
        }
        prevPTS = pts

        if !opts.dump.isEmpty, let mid {
            dumpSeen += 1
            if dumpSeen > opts.dumpAfter && dumpSeen <= opts.dumpAfter + 6 {
                let k = dumpSeen - opts.dumpAfter, m = mid, o = shown, dir = opts.dump
                dumpQueue.async {
                    savePNG(m, String(format: "%@/%02d_a_mid.png", dir, k)); savePNG(o, String(format: "%@/%02d_b_orig.png", dir, k))
                    Log.shared.line("dumped pair \(k)")
                }
            }
        }
        var readyAt: Double?
        if let mid {
            let ready = hostNow()
            readyAt = CMTimeGetSeconds(ready)
            interpMs.append(ms(CMTimeSubtract(ready, t0)))
            readyMs.append(ms(CMTimeSubtract(ready, pts)))
            scheduler.observeReady(readyAt!, for: frameIn)
            let lateBy = ms(CMTimeSubtract(ready, midTime))
            if lateBy > 0 { lateMids += 1 }
            // One line per picture that was late or slow, with where its time went.
            if scheduler.warmedUp, lateBy > 0 || interpMs.last! > 33 {
                Log.shared.line(String(format: "event %@: %@ | late by %.1f ms | delivery %.1f | interp %.1f | frame gap %.1f ms",
                                       Log.clock(), lateBy > 8 ? "dropped" : (lateBy > 0 ? "late" : "slow"), lateBy, ms(CMTimeSubtract(arrival, pts)), interpMs.last!, gapMs))
            }
            if lateBy > 8 { droppedMids += 1 }          // too late to be useful: show only the original
            else {
                enqueue(mid, at: midTime); mids += 1
            }
        }
        if hostNow() > origTime { lateOrig += 1 }
        enqueue(shown, at: origTime)
        procMs.append(ms(CMTimeSubtract(hostNow(), arrival)))
        if let trace {
            var row = TraceRow(kind: .frame)
            row.frame = frameIn; row.arrival = CMTimeGetSeconds(arrival); row.ready = readyAt
            row.vsync = grid; row.mode = "\(mode)"; row.plan = plan
            trace.add(row)
        }

        // Quality statistics, after the frames are on their way.
        if let tiled, let work {
            let wl = meanLuma(work)
            if let mid {
                lumaSteps.append(abs(meanLuma(mid) - (wl + prevWorkLuma) / 2))
                seamDiffs.append(tiled.lastSeamDiff); textureDiffs.append(tiled.lastTextureDiff)
            }
            prevWorkLuma = wl
        }
        collector.observe(pb, pts: pts, gapMs: gapMs, mode: mode)
        report()
    }

    private func report() {
        let now = hostNow()
        let span = CMTimeGetSeconds(CMTimeSubtract(now, lastReport))
        guard span >= 1 else { return }
        let srcIs60 = currentActiveSourceFps() >= 50
        var stats: String
        if passing || fastSourceNoted {
            seenLock.lock(); let fresh = srcIs60 ? newPictures : frames; newPictures = 0; seenLock.unlock()
            stats = tr("信号 %.0f Hz · 新画面 %.0f fps · %.0f ms", "%.0f Hz signal · %.0f fps new · %.0f ms",
                       Double(frames) / span, Double(fresh) / span, percentile(procMs, 0.95))
            Log.shared.line(String(format: "src %@ in %.1f fps | pass-through | device delivery p50 %.1f p95 %.1f ms | our processing p95 %.2f ms (arrival -> display layer; excludes vsync and compositor)",
                                   sourceSize, Double(frames) / span, percentile(deliveryMs, 0.5), percentile(deliveryMs, 0.95), percentile(procMs, 0.95)))
        } else {
            // Scheduled hold from capture timestamp to the original's display time. Not included: delay inside the
            // capture device before the timestamp, waiting for the next display refresh, and the system compositor.
            let hold = percentile(holdMs, 0.5)
            stats = String(format: "%.1f fps · %.0f ms · ", Double(frames + mids) / span, hold) + tr("丢帧 %d", "%d drops", droppedMids)
            Log.shared.line(String(format: "src %@ in %.1f fps | out %.1f fps | mid %d late %d dropped %d fail %d | orig late %d | delivery p50 %.1f p95 %.1f ms | ready p95 %.1f ms | interp p95 %.1f ms | offset %.1f ms | hold to refresh p50 %.1f p95 %.1f ms (%@) | beyond delivery %.1f ms",
                                   sourceSize, Double(frames) / span, Double(frames + mids) / span, mids, lateMids, droppedMids, failed, lateOrig,
                                   percentile(deliveryMs, 0.5), percentile(deliveryMs, 0.95), percentile(readyMs, 0.95), percentile(interpMs, 0.95),
                                   scheduler.effOffsetMs, hold, percentile(holdMs, 0.95), opts.vsync && vsPeriod > 0.004 ? "on refresh grid" : "not aligned",
                                   hold - percentile(deliveryMs, 0.5)))
        }
        pendingLock.lock(); let skips = busySkips; pendingLock.unlock()
        if srcIs60 && !opts.legacyPick { Log.shared.line("   skipped while busy so far \(skips) | picked half: \(pickParity), switches so far \(paritySwitches) | picks so far by gap 25:\(pickGaps[0]) 33:\(pickGaps[1]) 42:\(pickGaps[2]) 50+:\(pickGaps[3]), same picture taken again \(samePictureAgain), repeat noise \(String(format: "%.3f", noiseFloor))") }
        if upscaler.mode == .metalfx {
            let u = upscaler, k = u.key
            if u.gpuMs.isEmpty { Log.shared.line("   upscale: none this period (\(u.lastSkip))") }
            else { Log.shared.line(String(format: "   upscale %dx%d->%dx%d gpu p50 %.2f p95 %.2f wall p50 %.2f p95 %.2f ms (%d pictures)", k.inW, k.inH, k.outW, k.outH,
                                          percentile(u.gpuMs, 0.5), percentile(u.gpuMs, 0.95), percentile(u.wallMs, 0.5), percentile(u.wallMs, 0.95), u.gpuMs.count)) }
        }
        upscaler.gpuMs.removeAll(keepingCapacity: true); upscaler.wallMs.removeAll(keepingCapacity: true)
        if !seamDiffs.isEmpty {
            if let tiled { Log.shared.line(String(format: "   stages: scale %.1f cut %.1f engine %.1f stitch %.1f ms", tiled.lastScaleMs, tiled.lastCropMs, tiled.lastEngineMs, tiled.lastStitchMs)) }
            Log.shared.line(String(format: "   seam: tiles differ %.2f in overlap (p95 %.2f) vs natural detail %.2f (0-255 scale)",
                                   seamDiffs.reduce(0, +) / Double(seamDiffs.count), percentile(seamDiffs, 0.95),
                                   textureDiffs.reduce(0, +) / Double(textureDiffs.count)))
            Log.shared.line(String(format: "   brightness: generated frame differs from its neighbours by %.2f (p95 %.2f) of 255",
                                   lumaSteps.reduce(0, +) / Double(max(1, lumaSteps.count)), percentile(lumaSteps, 0.95)))
            seamDiffs.removeAll(); textureDiffs.removeAll(); lumaSteps.removeAll()
        }
        if let curAudio = audio {
            let snap = curAudio.takeSnapshot()
            Log.shared.line(String(format: "   audio: %d buffers, delayed %.0f ms, clock resyncs %d, renderer failures %d", snap.buffers, snap.delay, snap.resyncs, snap.failures) + " | " + snap.dbg)
        }
        DispatchQueue.main.async { self.onStats?(stats) }
        holdMs.removeAll()
        frames = 0; mids = 0; lateMids = 0; lateOrig = 0; failed = 0; droppedMids = 0
        if !(passing || fastSourceNoted) { seenLock.lock(); newPictures = 0; seenLock.unlock() }
        deliveryMs.removeAll(); readyMs.removeAll(); interpMs.removeAll(); procMs.removeAll()
        lastReport = now
    }
}

// MARK: - Console UI (card-row menu, toast, stats pill)

/// One card of the menu. The view reads it on every render; the closures read and change the live pipeline.
struct MenuItem {
    let title: String
    let symbol: String                 // SF Symbol name
    let options: () -> [String]
    let current: () -> Int             // -1: an action item, no option is "the current one"
    let apply: (Int) -> Void
    let note: (Int) -> String
}

/// Colors and sizes of the chosen UI prototype, which is drawn on a 1280x720 artboard.
enum Look {
    static func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
    }
    static let white = CGColor(gray: 1, alpha: 1)
    static let clear = CGColor(gray: 0, alpha: 0)
    static let base = rgb(0x05070d)
    static let dim = rgb(0xa7b0c0)
    static let noteText = rgb(0xc4cbd8)
    static let hintText = rgb(0x6b7487)
    static let cardFocused = rgb(0x24304a)
    static let card = rgb(0x1a2133, 0.92)
    static let toast = rgb(0x141a28)
    static let pill = rgb(0x0b0f19, 0.92)
    static let transition: CFTimeInterval = 0.12

    /// Artboard pixels to points for a view of this height: 1.5 on a 1080-point 4K TV.
    static func scale(_ height: CGFloat) -> CGFloat { min(2, max(0.75, height / 720)) }

    static func text(_ s: String, size: CGFloat, weight: NSFont.Weight, color: CGColor, lineHeight: CGFloat? = nil, digits: Bool = false) -> NSAttributedString {
        let font = digits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(cgColor: color) ?? NSColor.white,
                                                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
        if let lineHeight {
            let p = NSMutableParagraphStyle()
            p.minimumLineHeight = lineHeight
            p.maximumLineHeight = lineHeight
            attrs[.paragraphStyle] = p
        }
        return NSAttributedString(string: s, attributes: attrs)
    }

    static func measure(_ a: NSAttributedString, width: CGFloat = .greatestFiniteMagnitude) -> CGSize {
        let r = a.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: ceil(r.width), height: ceil(r.height))
    }

    /// CATextLayer's own truncation draws a cut-off line half a line too low (seen with CJK text), so single lines are cut here.
    static func fitted(_ a: NSAttributedString, width: CGFloat) -> NSAttributedString {
        guard measure(a).width > width, a.length > 0 else { return a }
        let attrs = a.attributes(at: 0, effectiveRange: nil)
        var chars = Array(a.string)
        while !chars.isEmpty {
            chars.removeLast()
            let t = NSAttributedString(string: String(chars) + "…", attributes: attrs)
            if measure(t).width <= width { return t }
        }
        return NSAttributedString(string: "", attributes: attrs)
    }

    static func textLayer(wrapped: Bool = false, align: CATextLayerAlignmentMode = .left) -> CATextLayer {
        let t = CATextLayer()
        t.isWrapped = wrapped
        t.truncationMode = .none
        t.alignmentMode = align
        return t
    }

    /// The bundle's AppIcon.icns; drawn here when the app runs outside its bundle.
    static let icon: CGImage = {
        var rect = CGRect(x: 0, y: 0, width: 256, height: 256)
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: url)?.cgImage(forProposedRect: &rect, context: nil, hints: nil) { return img }
        let ctx = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        drawMacapIcon(ctx, size: 256)
        return ctx.makeImage()!
    }()

    /// Same drawing as tools/make_icon.swift (prototype SVG coordinates: viewBox 256, y down).
    static func drawMacapIcon(_ ctx: CGContext, size: CGFloat) {
        let k = size / 256
        ctx.saveGState()
        ctx.translateBy(x: 0, y: size)
        ctx.scaleBy(x: k, y: -k)
        ctx.setFillColor(rgb(0xefebe2))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 24, y: 24, width: 208, height: 208), cornerWidth: 48, cornerHeight: 48, transform: nil))
        ctx.fillPath()
        ctx.setStrokeColor(rgb(0x1b1a17))
        ctx.setLineWidth(6)
        ctx.stroke(CGRect(x: 52, y: 62, width: 100, height: 74))
        ctx.stroke(CGRect(x: 104, y: 120, width: 100, height: 74))
        ctx.setFillColor(rgb(0xbf3320))
        ctx.fill(CGRect(x: 78, y: 91, width: 100, height: 74))
        ctx.restoreGState()
    }

    private static var symbols: [String: CGImage] = [:]

    /// A white SF Symbol fitted into a square of `box` points.
    static func symbol(_ name: String, box: CGFloat, scale: CGFloat) -> CGImage? {
        let key = "\(name)@\(box)x\(scale)"
        if let hit = symbols[key] { return hit }
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: box, weight: .regular)) else { return nil }
        let px = Int((box * scale).rounded(.up))
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        let k = min(box / img.size.width, box / img.size.height)
        let w = img.size.width * k, h = img.size.height * k
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        img.draw(in: CGRect(x: (box - w) / 2, y: (box - h) / 2, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(white)
        ctx.fill(CGRect(x: 0, y: 0, width: box, height: box))
        let out = ctx.makeImage()
        symbols[key] = out
        return out
    }
}

/// Full-window console menu: top bar, a row of cards (one per MenuItem), and the focused card's options.
/// Static layers only. It animates (Look.transition) on open, close and focus change, and draws nothing while closed.
final class CardMenuView: NSView {
    var items: [MenuItem] = []
    var stats = "" { didSet { if isOpen && stats != oldValue { still { self.layoutTopBar() } } } }
    var hint = "" { didSet { if isOpen && hint != oldValue { still { self.layoutHint() } } } }
    private(set) var isOpen = false
    private var focus = 0
    private var option = 0
    private var rowShift: CGFloat = 0

    private final class Card {
        let ring = CALayer()
        let body = CALayer()
        let icon = CALayer()
        let value = Look.textLayer(align: .center)
    }

    private let scrim = CAGradientLayer()
    private let iconLayer = CALayer()
    private let nameLayer = Look.textLayer()
    private let statsLayer = Look.textLayer(align: .right)
    private var cards: [Card] = []
    private var cardRects: [CGRect] = []
    private let titleLayer = Look.textLayer()
    private var pillLayers: [CALayer] = []
    private var pillRects: [CGRect] = []
    private let noteLayer = Look.textLayer(wrapped: true)
    private let hintLayer = Look.textLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
        isHidden = true
        scrim.startPoint = CGPoint(x: 0, y: 0.5)
        scrim.endPoint = CGPoint(x: 1, y: 0.5)
        scrim.colors = [Look.rgb(0x05070d, 0.96), Look.rgb(0x05070d, 0.82), Look.rgb(0x05070d, 0.35)]
        scrim.locations = [0, 0.5, 1]
        iconLayer.contents = Look.icon
        iconLayer.contentsGravity = .resizeAspect
        for l in [scrim, iconLayer, nameLayer, statsLayer, titleLayer, noteLayer, hintLayer] { layer?.addSublayer(l) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var s: CGFloat { Look.scale(bounds.height) }
    private var px: CGFloat { window?.backingScaleFactor ?? 2 }

    /// Bounds-relative rect in artboard orientation (y down) to layer geometry (y up).
    private func up(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: bounds.height - r.maxY, width: r.width, height: r.height) }

    private func still(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private func currentOrFirst(_ i: Int) -> Int { max(0, items[i].current()) }

    // MARK: Commands

    func setOpen(_ open: Bool) {
        guard open != isOpen, let root = layer else { return }
        isOpen = open
        CATransaction.begin()
        CATransaction.setAnimationDuration(Look.transition)
        if open {
            if !items.isEmpty { focus = min(focus, items.count - 1); option = currentOrFirst(focus) }
            still { root.opacity = 0; self.render() }
            isHidden = false
            root.opacity = 1
        } else {
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, !self.isOpen else { return }
                self.isHidden = true
            }
            root.opacity = 0
        }
        CATransaction.commit()
    }

    /// Re-read every item from the model (after a setting changed somewhere).
    func reload() {
        guard isOpen else { return }
        still { render() }
    }

    func moveFocus(_ d: Int) {
        guard isOpen, !items.isEmpty else { return }
        let f = min(items.count - 1, max(0, focus + d))
        guard f != focus else { return }
        focus = f
        option = currentOrFirst(f)
        animated { render() }
    }

    func moveOption(_ d: Int) {
        guard isOpen, !items.isEmpty else { return }
        let n = items[focus].options().count
        let o = min(n - 1, max(0, option + d))
        guard o != option else { return }
        option = o
        animated { render() }
    }

    func activate() {
        guard isOpen, !items.isEmpty, option < items[focus].options().count else { return }
        items[focus].apply(option)
        reload()
    }

    private func animated(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(Look.transition)
        body()
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let top = CGPoint(x: p.x, y: bounds.height - p.y)
        if let i = cardRects.firstIndex(where: { $0.contains(top) }) {
            if i != focus { focus = i; option = currentOrFirst(i); animated { render() } }
        } else if let j = pillRects.firstIndex(where: { $0.contains(top) }) {
            option = j
            activate()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reload()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reload()
    }

    // MARK: Layout (artboard units times s, y down, converted by up())

    private func render() {
        guard !items.isEmpty else { return }
        option = min(option, max(0, items[focus].options().count - 1))
        scrim.frame = bounds
        layoutTopBar()
        layoutCards()
        layoutDetails()
        layoutHint()
    }

    private func layoutTopBar() {
        let s = s, px = px
        iconLayer.frame = up(CGRect(x: 64 * s, y: 40 * s, width: 40 * s, height: 40 * s))
        let name = Look.text("Macap", size: 20 * s, weight: .light, color: Look.white)
        let nsz = Look.measure(name)
        nameLayer.string = name
        nameLayer.contentsScale = px
        nameLayer.frame = up(CGRect(x: 118 * s, y: 60 * s - nsz.height / 2, width: nsz.width + 2, height: nsz.height))
        let st = Look.fitted(Look.text(stats, size: 14 * s, weight: .regular, color: Look.dim, digits: true), width: bounds.width / 2)
        let ssz = Look.measure(st)
        statsLayer.string = st
        statsLayer.contentsScale = px
        let w = min(ssz.width + 2, bounds.width / 2)
        statsLayer.frame = up(CGRect(x: bounds.width - 64 * s - w, y: 60 * s - ssz.height / 2, width: w, height: ssz.height))
    }

    private func layoutCards() {
        let s = s, px = px
        while cards.count < items.count {
            let c = Card()
            c.body.addSublayer(c.icon)
            c.body.addSublayer(c.value)
            layer?.addSublayer(c.ring)
            layer?.addSublayer(c.body)
            cards.append(c)
        }
        while cards.count > items.count {
            let c = cards.removeLast()
            c.ring.removeFromSuperlayer()
            c.body.removeFromSuperlayer()
        }
        let pad = 64 * s, gap = 22 * s, rowTop = 116 * s, rowH = 160 * s
        let sizes = items.indices.map { $0 == focus ? 150 * s : 118 * s }
        var starts: [CGFloat] = []
        var x: CGFloat = 0
        for w in sizes { starts.append(x); x += w + gap }
        let total = x - gap, avail = bounds.width - 2 * pad
        let f0 = starts[focus], f1 = f0 + sizes[focus]
        if f0 < rowShift { rowShift = f0 }
        if f1 - rowShift > avail { rowShift = f1 - avail }
        rowShift = max(0, min(rowShift, total - avail))

        cardRects = []
        for (i, c) in cards.enumerated() {
            let on = i == focus, w = sizes[i]
            let r = CGRect(x: pad + starts[i] - rowShift, y: rowTop + (rowH - w) / 2, width: w, height: w)
            cardRects.append(r)
            let item = items[i], opts = item.options(), cur = item.current()
            c.ring.frame = up(r.insetBy(dx: -6 * s, dy: -6 * s))
            c.ring.cornerRadius = 22 * s
            c.ring.backgroundColor = Look.rgb(0xffffff, 0.18)
            c.ring.opacity = on ? 1 : 0
            c.body.frame = up(r)
            c.body.cornerRadius = 16 * s
            c.body.borderWidth = 3 * s
            c.body.borderColor = on ? Look.white : Look.clear
            c.body.backgroundColor = on ? Look.cardFocused : Look.card
            c.body.shadowColor = Look.rgb(0x000000)
            c.body.shadowOpacity = on ? 0.6 : 0
            c.body.shadowRadius = 20 * s
            c.body.shadowOffset = CGSize(width: 0, height: -16 * s)
            c.body.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: r.size), cornerWidth: 16 * s, cornerHeight: 16 * s, transform: nil)

            let label = Look.fitted(Look.text(opts.indices.contains(cur) ? opts[cur] : item.title, size: 12 * s, weight: .regular, color: on ? Look.white : Look.dim), width: w - 16 * s)
            let lh = Look.measure(label).height
            let icon = 34 * s, glyph = 28 * s, contentTop = (w - icon - 10 * s - lh) / 2
            c.icon.contents = Look.symbol(item.symbol, box: glyph, scale: px)
            c.icon.contentsScale = px
            c.icon.frame = CGRect(x: (w - glyph) / 2, y: w - contentTop - icon + (icon - glyph) / 2, width: glyph, height: glyph)
            c.value.string = label
            c.value.contentsScale = px
            c.value.frame = CGRect(x: 8 * s, y: w - contentTop - icon - 10 * s - lh, width: w - 16 * s, height: lh)
        }
    }

    private func layoutDetails() {
        let s = s, px = px
        let item = items[focus], opts = item.options(), cur = item.current()
        let left = 64 * s, maxW = min(620 * s, bounds.width - 2 * left)
        var y = 312 * s

        let title = Look.text(item.title, size: 52 * s, weight: .light, color: Look.white, lineHeight: 57.2 * s)
        let tsz = Look.measure(title, width: maxW)
        titleLayer.string = title
        titleLayer.contentsScale = px
        titleLayer.frame = up(CGRect(x: left, y: y, width: maxW, height: tsz.height))
        y += tsz.height + 18 * s

        still {
            pillLayers.forEach { $0.removeFromSuperlayer() }
            pillLayers = []
            pillRects = []
            var x = left
            let h = 48 * s
            for (j, o) in opts.enumerated() {
                let selected = j == cur
                let label = Look.text(o, size: 16 * s, weight: .semibold, color: selected ? Look.base : Look.white)
                let lsz = Look.measure(label)
                let w = lsz.width + 52 * s
                if x > left && x + w > left + maxW { x = left; y += h + 10 * s }
                let r = CGRect(x: x, y: y, width: w, height: h)
                pillRects.append(r)
                if j == option {
                    let ring = CALayer()
                    ring.frame = up(r.insetBy(dx: -5 * s, dy: -5 * s))
                    ring.cornerRadius = h / 2 + 5 * s
                    ring.borderWidth = 2 * s
                    ring.borderColor = Look.white
                    pillLayers.append(ring)
                }
                let p = CALayer()
                p.frame = up(r)
                p.cornerRadius = h / 2
                p.borderWidth = 2 * s
                p.borderColor = selected || j == option ? Look.white : Look.rgb(0xffffff, 0.35)
                p.backgroundColor = selected ? Look.white : Look.clear
                let t = Look.textLayer(align: .center)
                t.string = label
                t.contentsScale = px
                t.frame = CGRect(x: 0, y: (h - lsz.height) / 2, width: w, height: lsz.height)
                p.addSublayer(t)
                pillLayers.append(p)
                x += w + 10 * s
            }
            pillLayers.forEach { layer?.addSublayer($0) }
        }
        y += 48 * s + 18 * s

        let note = Look.text(opts.isEmpty ? "" : item.note(option), size: 18 * s, weight: .light, color: Look.noteText, lineHeight: 28.8 * s)
        let nsz = Look.measure(note, width: maxW)
        noteLayer.string = note
        noteLayer.contentsScale = px
        noteLayer.frame = up(CGRect(x: left, y: y, width: maxW, height: nsz.height))
    }

    private func layoutHint() {
        let s = s
        let h = Look.fitted(Look.text(hint, size: 12 * s, weight: .regular, color: Look.hintText), width: bounds.width - 128 * s)
        let sz = Look.measure(h)
        hintLayer.string = h
        hintLayer.contentsScale = px
        hintLayer.frame = up(CGRect(x: 64 * s, y: bounds.height - 40 * s - sz.height, width: min(sz.width + 2, bounds.width - 128 * s), height: sz.height))
    }
}

/// Top-right toast: icon, bold first line, grey second line. Hides 2 s after the last show.
final class ToastView: NSView {
    private let iconLayer = CALayer()
    private let titleLayer = Look.textLayer(wrapped: true)
    private let detailLayer = Look.textLayer(wrapped: true)
    private var hideWork: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
        isHidden = true
        autoresizingMask = [.minXMargin, .minYMargin]
        layer?.backgroundColor = Look.toast
        layer?.shadowColor = Look.rgb(0x000000)
        layer?.shadowOpacity = 0.5
        iconLayer.contents = Look.icon
        iconLayer.contentsGravity = .resizeAspect
        for l in [iconLayer, titleLayer, detailLayer] { layer?.addSublayer(l) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(title: String, detail: String) {
        guard let host = superview, let root = layer else { return }
        let s = Look.scale(host.bounds.height), px = window?.backingScaleFactor ?? 2
        let w = 340 * s, textX = 16 * s + 40 * s + 14 * s, textW = w - textX - 16 * s
        let t = Look.text(title, size: 15 * s, weight: .semibold, color: Look.white)
        let d = Look.text(detail, size: 13 * s, weight: .regular, color: Look.dim)
        let tsz = Look.measure(t, width: textW)
        let dsz = detail.isEmpty ? .zero : Look.measure(d, width: textW)
        let textH = tsz.height + (detail.isEmpty ? 0 : 3 * s + dsz.height)
        let h = max(40 * s, textH) + 28 * s
        let top = (h - textH) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = NSRect(x: host.bounds.width - 32 * s - w, y: host.bounds.height - 28 * s - h, width: w, height: h)
        root.cornerRadius = 14 * s
        root.shadowRadius = 18 * s
        root.shadowOffset = CGSize(width: 0, height: -12 * s)
        root.shadowPath = CGPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerWidth: 14 * s, cornerHeight: 14 * s, transform: nil)
        iconLayer.frame = CGRect(x: 16 * s, y: (h - 40 * s) / 2, width: 40 * s, height: 40 * s)
        titleLayer.string = t
        titleLayer.contentsScale = px
        titleLayer.frame = CGRect(x: textX, y: h - top - tsz.height, width: textW, height: tsz.height)
        detailLayer.string = d
        detailLayer.contentsScale = px
        detailLayer.frame = CGRect(x: textX, y: h - top - textH, width: textW, height: dsz.height)
        detailLayer.isHidden = detail.isEmpty
        CATransaction.commit()
        isHidden = false
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.isHidden = true }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
}

/// Bottom-left stats pill. `nil` hides it.
final class StatsPillView: NSView {
    private let textLayer = Look.textLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
        isHidden = true
        autoresizingMask = [.maxXMargin, .maxYMargin]
        layer?.backgroundColor = Look.pill
        layer?.addSublayer(textLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ line: String?) {
        guard let line, let host = superview else { isHidden = true; return }
        let s = Look.scale(host.bounds.height)
        let t = Look.text(line, size: 13 * s, weight: .regular, color: Look.white, digits: true)
        let sz = Look.measure(t)
        let h = sz.height + 12 * s, w = sz.width + 28 * s
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = NSRect(x: 28 * s, y: 24 * s, width: w, height: h)
        layer?.cornerRadius = h / 2
        textLayer.string = t
        textLayer.contentsScale = window?.backingScaleFactor ?? 2
        textLayer.frame = CGRect(x: 14 * s, y: 6 * s, width: sz.width + 1, height: sz.height)
        CATransaction.commit()
        isHidden = false
    }
}

/// Bottom-right "Settings  P" button. It appears while the mouse moves over the picture and fades 2 s after it stops.
final class SettingsButtonView: NSView {
    var onClick: (() -> Void)?
    private let iconLayer = CALayer()
    private let textLayer = Look.textLayer()
    private var fadeWork: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
        isHidden = true
        autoresizingMask = [.minXMargin, .maxYMargin]
        layer?.backgroundColor = Look.pill
        layer?.opacity = 0
        layer?.addSublayer(iconLayer)
        layer?.addSublayer(textLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func mouseDown(with event: NSEvent) { onClick?() }

    func reveal() {
        guard let host = superview else { return }
        let s = Look.scale(host.bounds.height), px = window?.backingScaleFactor ?? 2
        let t = Look.text(tr("设置", "Settings") + "   P", size: 14 * s, weight: .medium, color: Look.white)
        let sz = Look.measure(t), glyph = 16 * s
        let h = max(sz.height, glyph) + 16 * s, w = 14 * s + glyph + 8 * s + sz.width + 16 * s
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = NSRect(x: host.bounds.width - 28 * s - w, y: 24 * s, width: w, height: h)
        layer?.cornerRadius = h / 2
        iconLayer.contents = Look.symbol("gearshape", box: glyph, scale: px)
        iconLayer.frame = CGRect(x: 14 * s, y: (h - glyph) / 2, width: glyph, height: glyph)
        textLayer.string = t
        textLayer.contentsScale = px
        textLayer.frame = CGRect(x: 14 * s + glyph + 8 * s, y: (h - sz.height) / 2, width: sz.width + 1, height: sz.height)
        CATransaction.commit()
        isHidden = false
        fade(to: 1, duration: 0.15)
        fadeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.conceal(hideCursor: true) }
        fadeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// `hideCursor`: the mouse went idle over the picture, so the pointer goes too until it moves again.
    func conceal(hideCursor: Bool = false) {
        fadeWork?.cancel()
        guard !isHidden else { return }
        fade(to: 0, duration: hideCursor ? 0.4 : 0) { [weak self] in
            guard let self, self.layer?.opacity == 0 else { return }
            self.isHidden = true
            if hideCursor { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }

    private func fade(to value: Float, duration: CFTimeInterval, done: (() -> Void)? = nil) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setCompletionBlock(done)
        layer?.opacity = value
        CATransaction.commit()
    }
}

// MARK: - App

/// A borderless window does not take key presses unless it says it can.
final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class ContentView: NSView {
    var buildContextMenu: (() -> NSMenu)?
    var onDoubleClickBackground: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClickBackground?()
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        buildContextMenu?()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var keepAwake: NSObjectProtocol?
    var window: NSWindow!
    var contentView: ContentView!
    var activeScreen: NSScreen?
    let pipeline = Pipeline()
    var displayLink: CADisplayLink?
    let toast = ToastView(frame: .zero)
    let statsPill = StatsPillView(frame: .zero)
    let settingsButton = SettingsButtonView(frame: .zero)
    private var liveStats: String?
    var hudPinned = Prefs.loadHudPinned()
    var installingHelper = false
    var runningBenchmark = false
    var isBorderlessFullscreen = false
    var savedWindowedFrame: NSRect?
    let cardMenu = CardMenuView(frame: .zero)
    private var menuOverVideo = false   // P opened the menu over a playing stream
    private var streamActive = false

    private let windowedStyleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    private let fullscreenWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)

    private var desiredWindowLevel: NSWindow.Level {
        isBorderlessFullscreen ? fullscreenWindowLevel : .normal
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        ProcessInfo.processInfo.environment["CI_HEADLESS"] != "1"
    }

    /// Toast for a status line ("title　　detail"). Forced lines always show; the rest only while the stats pill is pinned.
    func showStatus(_ text: String, force: Bool = false) {
        cardMenu.reload()
        guard hudPinned || force else { return }
        let parts = text.components(separatedBy: "　　")
        toast.show(title: parts[0], detail: parts.dropFirst().joined(separator: " "))
    }

    func applicationWillTerminate(_ notification: Notification) {
        window?.orderOut(nil)
        // A benchmark or an unfinished frame may still run in the engine. exit() runs the global destructors under that
        // thread, so leave without them.
        if !pipeline.shutdown() || runningBenchmark {
            Log.shared.line("quit while the GPU is busy: skipping exit handlers")
            Log.shared.flush()
            UserDefaults.standard.synchronize()
            _exit(0)
        }
    }

    @objc func refreshTick(_ link: CADisplayLink) {
        pipeline.updateVsync(target: link.targetTimestamp, period: link.targetTimestamp - link.timestamp)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isHeadless = ProcessInfo.processInfo.environment["CI_HEADLESS"] == "1"
        if !isHeadless && opts.file.isEmpty {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                guard granted else {
                    Log.shared.line("camera permission denied")
                    DispatchQueue.main.async { self.showCameraPermissionAlertAndExit() }
                    return
                }
                let go = { DispatchQueue.main.async { self.begin() } }
                if !self.pipeline.isAudioEnabled { go(); return }
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    if !ok { Log.shared.line("microphone permission denied: no sound from the capture device") }
                    go()
                }
            }
        } else if !opts.file.isEmpty {
            DispatchQueue.main.async { self.begin() }
        } else {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                guard granted else { Log.shared.line("camera permission denied"); DispatchQueue.main.async { NSApp.terminate(nil) }; return }
                DispatchQueue.main.async { self.begin() }
            }
        }
    }

    private func showCameraPermissionAlertAndExit() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = tr("需要摄像头权限", "Camera access needed")
        alert.informativeText = tr("macOS 把采集卡当作摄像头。请在 系统设置 › 隐私与安全性 › 摄像头 中打开 Macap，然后重新打开 Macap。",
                                   "macOS treats the capture card as a camera. Turn on Macap in System Settings › Privacy & Security › Camera, then reopen Macap.")
        alert.addButton(withTitle: tr("打开系统设置", "Open System Settings"))
        alert.addButton(withTitle: tr("退出", "Quit"))
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
        NSApp.terminate(nil)
    }

    private func displayID(_ s: NSScreen) -> CGDirectDisplayID {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
    }

    private func diagonal(_ s: NSScreen) -> Double {
        let mm = CGDisplayScreenSize(displayID(s))
        return Double((mm.width * mm.width + mm.height * mm.height).squareRoot())
    }

    private func attachDisplayLink(to screen: NSScreen) {
        displayLink?.invalidate()
        let link = screen.displayLink(target: self, selector: #selector(refreshTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func defaultWindowedRect(on screen: NSScreen) -> NSRect {
        let vis = screen.visibleFrame
        let w = min(1240.0, max(860.0, vis.width * 0.80))
        let h = min(760.0, max(580.0, vis.height * 0.82))
        let x = vis.origin.x + (vis.width - w) * 0.5
        let y = vis.origin.y + (vis.height - h) * 0.5
        return NSRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }

    private func setBorderlessFullscreen(_ targetFull: Bool) {
        guard let window, let screen = activeScreen ?? window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        if targetFull == isBorderlessFullscreen { return }
        if targetFull {
            savedWindowedFrame = window.frame
            isBorderlessFullscreen = true
            window.styleMask = [.borderless]
            window.isMovableByWindowBackground = false
            window.level = fullscreenWindowLevel
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.setFrame(screen.frame, display: true)
        } else {
            isBorderlessFullscreen = false
            window.level = .normal
            window.collectionBehavior = [.managed]
            window.styleMask = windowedStyleMask
            window.titlebarAppearsTransparent = true
            window.title = "Macap"
            window.isMovableByWindowBackground = true
            let restore = savedWindowedFrame ?? defaultWindowedRect(on: screen)
            window.setFrame(restore, display: true)
        }
        window.contentView = contentView
        contentView.layer?.contentsScale = screen.backingScaleFactor
        pipeline.layer.contentsScale = screen.backingScaleFactor
        pipeline.layer.frame = contentView.bounds
        pipeline.updateDisplayTarget()
        window.makeKeyAndOrderFront(nil)
        updateMenuVisibility()
        if !targetFull { offerPendingUpdate() }
    }

    func windowDidResize(_ notification: Notification) {
        guard let contentView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pipeline.layer.frame = contentView.bounds
        CATransaction.commit()
        pipeline.updateDisplayTarget()
    }

    private func moveToScreen(_ screen: NSScreen, savePref: Bool) {
        activeScreen = screen
        if savePref { Prefs.saveScreenName(screen.localizedName) }
        if isBorderlessFullscreen {
            window.setFrame(screen.frame, display: true)
        } else {
            let rect = defaultWindowedRect(on: screen)
            savedWindowedFrame = rect
            window.setFrame(rect, display: true)
        }
        contentView.layer?.contentsScale = screen.backingScaleFactor
        pipeline.layer.contentsScale = screen.backingScaleFactor
        pipeline.layer.frame = contentView.bounds
        pipeline.updateDisplayTarget()
        attachDisplayLink(to: screen)
        showStatus(tr("屏幕：", "Display: ") + screen.localizedName, force: true)
    }

    // MARK: - Card-row menu

    private func activeScreenIndex() -> Int {
        let id = activeScreen.map { displayID($0) } ?? 0
        return NSScreen.screens.firstIndex { displayID($0) == id } ?? -1
    }

    private func makeMenuItems() -> [MenuItem] {
        let p = pipeline
        let modes = Mode.byKey
        let widths = [0, 2560, 1920]
        let gains = [0.0, 12.0, 20.0, 26.0]
        func notes(_ n: [String]) -> (Int) -> String { { n.indices.contains($0) ? n[$0] : "" } }
        return [
            MenuItem(title: tr("补帧", "Interpolation"), symbol: "square.on.square",
                     options: { modes.map(\.title) },
                     current: { modes.firstIndex(of: p.requestedMode) ?? -1 },
                     apply: { p.setMode(modes[$0]) },
                     note: notes([tr("不补帧，直接显示采集画面。", "No interpolation. Shows the captured picture."),
                           tr("整幅画面缩到 1280×720 以内补帧。", "Interpolates the whole picture at up to 1280×720."),
                           tr("分 4 块补帧，每块 1280×720，拼成 2496×1404。", "Interpolates 4 tiles of 1280×720, joined into 2496×1404."),
                           tr("分 9 块补帧，每块 960×540，拼成 2752×1548。", "Interpolates 9 tiles of 960×540, joined into 2752×1548."),
                           tr("分 9 块补帧，每块 1120×632，拼成 3200×1800。", "Interpolates 9 tiles of 1120×632, joined into 3200×1800.")])),
            MenuItem(title: tr("分辨率", "Resolution"), symbol: "viewfinder",
                     options: { ["4K", "2K", "1080p"] },
                     current: { let w = p.currentMaxWidth; return w == 0 ? 0 : (w <= 1920 ? 2 : 1) },
                     apply: { p.selectMaxWidth(widths[$0]) },
                     note: notes([tr("按 3840×2160 采集。", "Captures at 3840×2160."),
                                  tr("按 2560×1440 采集。", "Captures at 2560×1440."),
                                  tr("按 1920×1080 采集。", "Captures at 1920×1080.")])),
            MenuItem(title: "MetalFX", symbol: "arrow.up.left.and.arrow.down.right",
                     options: { [tr("关", "Off"), tr("开", "On")] },
                     current: { p.upscaler.mode == .metalfx ? 1 : 0 },
                     apply: { if ($0 == 1) != (p.upscaler.mode == .metalfx) { p.toggleUpscale() } },
                     note: notes([tr("由 macOS 拉伸到屏幕尺寸。", "macOS scales the picture to the screen."),
                                  tr("由 MetalFX 放大到屏幕尺寸。", "MetalFX scales the picture to the screen.")])),
            MenuItem(title: tr("状态条", "Stats"), symbol: "chart.xyaxis.line",
                     options: { [tr("隐藏", "Hide"), tr("显示", "Show")] },
                     current: { [unowned self] in self.hudPinned ? 1 : 0 },
                     apply: { [unowned self] in self.setHudPinned($0 == 1) },
                     note: notes([tr("屏幕上只有画面。", "Only the picture on screen."),
                                  tr("角落显示帧率和延迟。", "Shows fps and delay in the corner.")])),
            MenuItem(title: tr("声音", "Audio"), symbol: "speaker.wave.2",
                     options: { [tr("关", "Off"), "+0 dB", "+12 dB", "+20 dB", "+26 dB"] },
                     current: {
                         guard p.isAudioEnabled else { return 0 }
                         let g = p.currentAudioGainDb
                         return 1 + (g < 6 ? 0 : (g < 16 ? 1 : (g < 23 ? 2 : 3)))
                     },
                     apply: { if $0 == 0 { p.setAudioEnabled(false) } else { p.setAudioGainDb(gains[$0 - 1]) } },
                     note: notes([tr("不播放采集卡的声音。", "Capture card audio off."),
                                  tr("原始音量。", "Original level."),
                                  tr("放大 12 dB。", "Adds 12 dB."),
                                  tr("放大 20 dB。默认值。", "Adds 20 dB. Default."),
                                  tr("放大 26 dB。", "Adds 26 dB.")])),
            MenuItem(title: tr("输入", "Input"), symbol: "cable.connector",
                     options: { [tr("自动", "Auto")] + videoDevices().map(\.localizedName) + [tr("PS Remote Play 窗口", "PS Remote Play Window"), tr("重新查找", "Rescan")] },
                     current: {
                         let pref = p.currentDevicePref
                         guard !pref.isEmpty else { return 0 }
                         let devs = videoDevices()
                         if pref == WindowCapture.remotePlayPref { return devs.count + 1 }
                         return devs.firstIndex { $0.localizedName.localizedCaseInsensitiveContains(pref) }.map { $0 + 1 } ?? 0
                     },
                     apply: { [unowned self] i in
                         let devs = videoDevices()
                         if i == 0 { p.selectVideoDevice("") }
                         else if i <= devs.count { p.selectVideoDevice(devs[i - 1].localizedName) }
                         else if i == devs.count + 1 { p.selectVideoDevice(WindowCapture.remotePlayPref) }
                         else { self.refreshDevices() }
                     },
                     note: { i in
                         let devs = videoDevices()
                         if i == 0 { return tr("自动找采集卡；没有采集卡时用 PS Remote Play 窗口。PS5 要关闭 HDCP，否则黑屏。", "Finds the capture card, or the PS Remote Play window when there is no card. Turn off HDCP on the PS5, or the picture stays black.") }
                         if i <= devs.count { return devs[i - 1].deviceType == .external ? tr("只用这台设备。", "Use only this device.") : tr("只用这台设备。它不是采集卡。", "Use only this device. It is not a capture card.") }
                         if i == devs.count + 1 { return tr("补帧 PS Remote Play 窗口的画面。需要屏幕录制权限。", "Interpolates the PS Remote Play window. Needs Screen Recording access.") }
                         return tr("重新查找设备。", "Look for devices again.")
                     }),
            MenuItem(title: tr("屏幕", "Display"), symbol: "display",
                     options: { NSScreen.screens.map { "\($0.localizedName)（\(Int($0.frame.width * $0.backingScaleFactor))×\(Int($0.frame.height * $0.backingScaleFactor))）" } },
                     current: { [unowned self] in self.activeScreenIndex() },
                     apply: { [unowned self] i in
                         let screens = NSScreen.screens
                         if screens.indices.contains(i) { self.moveToScreen(screens[i], savePref: true) }
                     },
                     note: { [unowned self] i in i == self.activeScreenIndex() ? tr("画面在这块屏幕上。", "The picture is on this display.") : tr("把画面移到这块屏幕。", "Move the picture to this display.") }),
            MenuItem(title: tr("语言", "Language"), symbol: "globe",
                     options: { Lang.allCases.map(\.name) },
                     current: { Lang.allCases.firstIndex(of: Lang.current) ?? 0 },
                     apply: { [unowned self] i in self.setLanguage(Lang.allCases[i]) },
                     note: { _ in tr("界面语言。", "Interface language.") }),
            MenuItem(title: tr("工具", "Tools"), symbol: "wrench.and.screwdriver",
                     options: { [unowned self] in
                         [self.runningBenchmark ? tr("测速中…", "Benchmarking…") : tr("测速 (B)", "Benchmark (B)"),
                          self.isBorderlessFullscreen ? tr("退出全屏 (F)", "Exit Fullscreen (F)") : tr("全屏 (F)", "Fullscreen (F)"),
                          tr("USB 直读 (U)", "Raw USB (U)")]
                     },
                     current: { -1 },
                     apply: { [unowned self] i in
                         switch i {
                         case 0: self.runHardwareBenchmarkDialog()
                         case 1: self.setBorderlessFullscreen(!self.isBorderlessFullscreen)
                         default: self.toggleRawUSB()
                         }
                     },
                     note: { [unowned self] i in
                         switch i {
                         case 0: return self.runningBenchmark ? tr("测速中，完成后弹窗显示结果。", "Benchmarking. The results open in a window.") : tr("测量每一档的补帧耗时，并推荐一档。", "Times each mode and recommends one.")
                         case 1: return self.isBorderlessFullscreen ? tr("回到窗口。", "Back to a window.") : tr("无边框全屏。", "Borderless fullscreen.")
                         default:
                             if p.usingRawUSB { return tr("已开启。再按一次关闭。", "On. Press again to turn it off.") }
                             return RawUVCCapture.verifyHelperBinary(RawUVCCapture.installedHelperPath).ok
                                 ? tr("不经过系统驱动，直接从 USB 读取画面。", "Reads video from USB directly, without the system driver.")
                                 : tr("需要先安装直读组件，安装时要管理员密码。", "Install the USB helper first. It asks for an admin password.")
                         }
                     }),
        ]
    }

    private func setLanguage(_ l: Lang) {
        guard l != Lang.current else { return }
        Lang.current = l
        Prefs.saveLanguage(l)
        setupMainMenu()
        DispatchQueue.main.async {   // the card menu is still inside activate(); rebuild after it returns
            self.cardMenu.items = self.makeMenuItems()
            self.updateMenuVisibility()
        }
    }

    /// Open while no stream plays; over a stream only after P (or --open-menu).
    private func updateMenuVisibility() {
        let streaming = pipeline.isStreaming
        cardMenu.hint = tr("← → 选择　↑ ↓ 改值　Return 确定　", "← → Select　↑ ↓ Change　Return OK　")
            + (streaming ? tr("Esc 返回游戏", "Esc Back to game") : tr("插上采集卡即开始", "Plug in a capture card to start"))
        cardMenu.stats = streaming ? (liveStats ?? tr("已连接 · ", "Connected · ") + pipeline.currentSourceSize) : tr("未检测到采集卡", "No capture card")
        cardMenu.setOpen(!streaming || menuOverVideo)
        cardMenu.reload()
        if cardMenu.isOpen { settingsButton.conceal() }
        updateStatsPill()
    }

    private func updateStatsPill() {
        statsPill.show(hudPinned && pipeline.isStreaming && !cardMenu.isOpen ? liveStats : nil)
    }

    @objc private func toggleMenu(_ sender: Any?) {
        if pipeline.isStreaming { menuOverVideo.toggle() }
        updateMenuVisibility()
    }

    @objc private func uiToggleFullscreen(_ sender: Any?) {
        setBorderlessFullscreen(!isBorderlessFullscreen)
    }

    private func refreshDevices() {
        cardMenu.reload()
        guard !pipeline.isStreaming else { return }
        if pipeline.start() {
            showStatus(tr("已连接（%@）", "Connected (%@)", pipeline.currentSourceSize), force: true)
        } else {
            showStatus(tr("未找到采集卡。检查 USB 和 HDMI。", "No capture card. Check USB and HDMI."), force: true)
        }
    }

    private func setHudPinned(_ on: Bool) {
        hudPinned = on
        Prefs.saveHudPinned(on)
        if on { showStatus(tr("状态条：开", "Stats: on"), force: true) }
        updateStatsPill()
        cardMenu.reload()
    }

    private func toggleRawUSB() {
        if !pipeline.usingRawUSB && !RawUVCCapture.verifyHelperBinary(RawUVCCapture.installedHelperPath).ok {
            promptInstallUVCHelper(activateAfterInstall: true)
            return
        }
        pipeline.toggleCaptureSource()
    }

    // MARK: - Menu Construction & Actions

    /// The menu bar: the app menu, then one menu per subject. Each menu is rebuilt from the live state when it opens.
    private var sectionFillers: [ObjectIdentifier: (NSMenu) -> Void] = [:]

    private var menuSections: [(title: String, fill: (NSMenu) -> Void)] {
        [(tr("补帧", "Interpolation"), fillInterpolationMenu),
         (tr("画面", "Picture"), fillPictureMenu),
         (tr("输入", "Input"), fillInputMenu),
         (tr("声音", "Audio"), fillAudioMenu),
         (tr("显示", "View"), fillViewMenu),
         (tr("帮助", "Help"), fillHelpMenu)]
    }

    private func setupMainMenu() {
        let main = NSMenu()
        sectionFillers.removeAll()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: tr("关于 Macap", "About Macap"), action: #selector(orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(.sectionHeader(title: tr("语言", "Language")))
        for l in Lang.allCases { addItem(l.name, #selector(menuSelectLanguage(_:)), on: l == Lang.current, to: appMenu).representedObject = l.rawValue }
        appMenu.addItem(.separator())
        let hideItem = NSMenuItem(title: tr("隐藏 Macap", "Hide Macap"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hideItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(hideItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: tr("退出 Macap", "Quit Macap"), action: #selector(menuQuit(_:)), keyEquivalent: "q")
        quitItem.target = self
        quitItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu

        for section in menuSections {
            let sub = NSMenu(title: section.title)
            sub.delegate = self
            sectionFillers[ObjectIdentifier(sub)] = section.fill
            let item = NSMenuItem(title: section.title, action: nil, keyEquivalent: "")
            item.submenu = sub
            main.addItem(item)
        }
        NSApp.mainMenu = main
    }

    @objc private func orderFrontStandardAboutPanel(_ sender: Any?) {
        window?.level = .normal
        NSApp.orderFrontStandardAboutPanel(sender)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if !self.installingHelper && !self.runningBenchmark { self.window?.level = self.desiredWindowLevel }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let fill = sectionFillers[ObjectIdentifier(menu)] else { return }
        menu.removeAllItems()
        menu.autoenablesItems = false
        fill(menu)
    }

    /// Right click or M: the same menus as the menu bar, one submenu each.
    private func buildPopupSettingsMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        for section in menuSections {
            let sub = NSMenu(title: section.title)
            sub.autoenablesItems = false
            section.fill(sub)
            let item = NSMenuItem(title: section.title, action: nil, keyEquivalent: "")
            item.submenu = sub
            m.addItem(item)
        }
        return m
    }

    private func popUpMenuOnWindow() {
        guard let view = contentView, let win = window else { return }
        let m = buildPopupSettingsMenu()
        let mouseInWin = win.mouseLocationOutsideOfEventStream
        let inside = view.bounds.contains(mouseInWin)
        let pt = inside ? mouseInWin : NSPoint(x: 32, y: max(48, view.bounds.height - 48))
        m.popUp(positioning: nil, at: pt, in: view)
    }

    /// The single-key shortcuts are handled by the key monitor before any menu sees them;
    /// a modifier-free key equivalent only shows the key at the right edge of the item.
    @discardableResult
    private func addItem(_ title: String, _ action: Selector?, key: String = "", on: Bool = false, enabled: Bool = true, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = []
        item.target = self
        item.state = on ? .on : .off
        item.isEnabled = enabled
        menu.addItem(item)
        return item
    }

    private func fillInterpolationMenu(_ menu: NSMenu) {
        let cur = pipeline.mode
        for m in Mode.byKey {
            addItem(m.title, #selector(menuSelectMode(_:)), key: String(m.key), on: cur == m, to: menu).tag = m.rawValue
        }
        menu.addItem(.separator())
        addItem(runningBenchmark ? tr("测速中…", "Benchmarking…") : tr("测速…", "Benchmark…"), #selector(menuRunBenchmark(_:)), key: "b",
                enabled: !runningBenchmark && !installingHelper, to: menu)
    }

    private func fillPictureMenu(_ menu: NSMenu) {
        menu.addItem(.sectionHeader(title: tr("分辨率", "Resolution")))
        let curMW = pipeline.currentMaxWidth
        for (label, mw) in [("4K", 0), ("2K", 2560), ("1080p", 1920)] {
            let on = curMW == mw || (mw == 2560 && curMW > 1920 && curMW < 3840) || (mw == 1920 && curMW > 0 && curMW <= 1920)
            addItem(label, #selector(menuSelectMaxWidth(_:)), on: on, to: menu).tag = mw
        }
        menu.addItem(.separator())
        addItem("MetalFX", #selector(menuToggleUpscale(_:)), key: "x", on: pipeline.upscaler.mode == .metalfx, to: menu)
        addItem(tr("状态条", "Stats"), #selector(menuToggleHud(_:)), key: "h", on: hudPinned, to: menu)
    }

    private func fillInputMenu(_ menu: NSMenu) {
        let curDevPref = pipeline.currentDevicePref
        addItem(tr("自动", "Auto"), #selector(menuSelectDevice(_:)), on: curDevPref.isEmpty, to: menu).representedObject = ""
        for d in videoDevices() {
            let on = !curDevPref.isEmpty && d.localizedName.localizedCaseInsensitiveContains(curDevPref)
            addItem(d.localizedName, #selector(menuSelectDevice(_:)), on: on, to: menu).representedObject = d.localizedName
        }
        addItem(tr("PS Remote Play 窗口", "PS Remote Play Window"), #selector(menuSelectDevice(_:)), on: curDevPref == WindowCapture.remotePlayPref, to: menu)
            .representedObject = WindowCapture.remotePlayPref
        menu.addItem(.separator())
        addItem(tr("USB 直读", "Raw USB"), #selector(menuToggleRawUSB(_:)), key: "u", on: pipeline.usingRawUSB, to: menu)
        let helperInstalled = RawUVCCapture.verifyHelperBinary(RawUVCCapture.installedHelperPath).ok
        addItem(helperInstalled ? tr("重装直读组件…", "Reinstall USB Helper…") : tr("安装直读组件…", "Install USB Helper…"),
                #selector(menuInstallHelper(_:)), enabled: !installingHelper, to: menu)
    }

    private func fillAudioMenu(_ menu: NSMenu) {
        let audOn = pipeline.isAudioEnabled
        addItem(tr("播放声音", "Play Audio"), #selector(menuToggleAudio(_:)), on: audOn, to: menu)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: tr("音量", "Volume")))
        let curGain = pipeline.currentAudioGainDb
        for db in [0.0, 12.0, 20.0, 26.0] {
            let label = "+\(Int(db)) dB" + (db == 20 ? tr("（默认）", " (default)") : "")
            addItem(label, #selector(menuSelectAudioGain(_:)), on: audOn && abs(curGain - db) < 1.5, enabled: audOn, to: menu).representedObject = NSNumber(value: db)
        }
    }

    private func fillViewMenu(_ menu: NSMenu) {
        let open = cardMenu.isOpen
        addItem(open ? tr("隐藏设置", "Hide Settings") : tr("显示设置", "Show Settings"), #selector(toggleMenu(_:)), key: "p",
                enabled: pipeline.isStreaming || !open, to: menu)
        addItem(isBorderlessFullscreen ? tr("退出全屏", "Exit Fullscreen") : tr("全屏", "Fullscreen"), #selector(uiToggleFullscreen(_:)), key: "f", to: menu)
            .keyEquivalentModifierMask = [.command]
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: tr("屏幕", "Display")))
        let curScrID = activeScreen.map { displayID($0) } ?? 0
        for s in NSScreen.screens {
            let title = "\(s.localizedName) (\(Int(s.frame.width * s.backingScaleFactor))×\(Int(s.frame.height * s.backingScaleFactor)))"
            addItem(title, #selector(menuSelectScreen(_:)), on: displayID(s) == curScrID, to: menu).representedObject = s
        }
    }

    private func fillHelpMenu(_ menu: NSMenu) {
        addItem(tr("保存最近 1 秒画面", "Save Last Second"), #selector(menuSaveSample(_:)), key: "s", to: menu)
        addItem(tr("显示日志", "Show Log"), #selector(menuRevealLog(_:)), to: menu)
        menu.addItem(.separator())
        if let n = UpdateCheck.newer {
            addItem(tr("更新到 %@…", "Update to %@…", n.version), #selector(menuOfferUpdate(_:)), enabled: !updating, to: menu)
        }
        addItem(tr("检查更新…", "Check for Updates…"), #selector(menuCheckUpdate(_:)), to: menu)
        addItem(tr("自动检查更新", "Check for Updates Automatically"), #selector(menuToggleUpdateCheck(_:)), on: UpdateCheck.enabled, to: menu)
    }

    @objc private func menuOfferUpdate(_ sender: NSMenuItem) {
        if let n = UpdateCheck.newer { offerUpdate(n, manual: true) }
    }

    @objc private func menuCheckUpdate(_ sender: NSMenuItem) {
        UpdateCheck.now(found: { [weak self] r in self?.offerUpdate(r, manual: true) },
                        say: { [weak self] msg in self?.showStatus(msg, force: true) })
    }

    private var pendingUpdate: Release?
    private var updating = false

    /// Asks whether to update now. An automatic check does not interrupt a game in fullscreen: the question then waits
    /// until the picture stops or fullscreen ends.
    func offerUpdate(_ r: Release, manual: Bool) {
        if !manual && pipeline.isStreaming && isBorderlessFullscreen {
            if pendingUpdate == nil { Log.shared.line("update \(r.version): the question waits until the game picture stops") }
            pendingUpdate = r; return
        }
        pendingUpdate = nil
        guard !updating else { return }
        window?.level = .normal
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = .informational
        a.messageText = tr("Macap %@ 可以更新", "Macap %@ is available", r.version)
        a.informativeText = tr("当前版本 %@。", "You have %@.", UpdateCheck.current) + "\n\n" + r.summary()
        a.addButton(withTitle: tr("更新", "Update"))
        a.addButton(withTitle: tr("以后", "Later"))
        a.addButton(withTitle: tr("跳过这个版本", "Skip This Version"))
        let resp = a.runModal()
        window?.level = desiredWindowLevel
        window?.makeKeyAndOrderFront(nil)
        switch resp {
        case .alertFirstButtonReturn: installUpdate(r)
        case .alertThirdButtonReturn:
            UpdateCheck.skipped = r.version
            showStatus(tr("已跳过 %@。帮助 › 检查更新… 仍然可以安装", "Skipped %@. Help › Check for Updates… can still install it", r.version), force: true)
        default: break
        }
    }

    private func installUpdate(_ r: Release) {
        updating = true
        showStatus(tr("正在下载 Macap %@…", "Downloading Macap %@…", r.version), force: true)
        Updater.prepare(r) { [weak self] result in
            guard let self else { return }
            self.updating = false
            switch result {
            case .success(let staged):
                self.showStatus(tr("安装好了，Macap 马上重新打开", "Installed. Macap opens again in a moment"), force: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { Updater.swapAndRelaunch(staged: staged) }
            case .failure(let f):
                Log.shared.line("update \(r.version) failed: \(f)")
                self.window?.level = .normal
                NSApp.activate(ignoringOtherApps: true)
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = tr("没能自动更新到 %@", "Could not update to %@ automatically", r.version)
                if case .needsMacOS = f {
                    UpdateCheck.skipped = r.version
                    a.informativeText = f.text
                    a.addButton(withTitle: tr("好", "OK"))
                    a.runModal()
                    self.window?.level = self.desiredWindowLevel
                    return
                }
                a.informativeText = f.text + "\n\n" + tr("可以从发布页下载 .dmg，再替换「应用程序」里的 Macap.app。", "You can download the .dmg from the release page and replace Macap.app in Applications.")
                a.addButton(withTitle: tr("打开发布页", "Open Release Page"))
                a.addButton(withTitle: tr("关闭", "Close"))
                if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(r.page) }
                self.window?.level = self.desiredWindowLevel
            }
        }
    }

    private func offerPendingUpdate() {
        guard let r = pendingUpdate, !(pipeline.isStreaming && isBorderlessFullscreen) else { return }
        DispatchQueue.main.async { self.offerUpdate(r, manual: false) }
    }

    @objc private func menuToggleUpdateCheck(_ sender: NSMenuItem) {
        UpdateCheck.enabled.toggle()
    }

    @objc private func menuToggleUpscale(_ sender: NSMenuItem) {
        pipeline.toggleUpscale()
        cardMenu.reload()
    }

    @objc private func menuSelectLanguage(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let l = Lang(rawValue: raw) { setLanguage(l) }
    }

    @objc private func menuSelectMode(_ sender: NSMenuItem) {
        if let m = Mode(rawValue: sender.tag) {
            pipeline.setMode(m)
            self.cardMenu.reload()
        }
    }

    @objc private func menuSelectMaxWidth(_ sender: NSMenuItem) {
        pipeline.selectMaxWidth(sender.tag)
        cardMenu.reload()
    }

    @objc private func menuSelectScreen(_ sender: NSMenuItem) {
        if let s = sender.representedObject as? NSScreen { moveToScreen(s, savePref: true) }
    }

    @objc private func menuSelectDevice(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String {
            pipeline.selectVideoDevice(name)
            cardMenu.reload()
        }
    }

    @objc private func menuToggleRawUSB(_ sender: NSMenuItem) {
        toggleRawUSB()
    }

    @objc private func menuInstallHelper(_ sender: NSMenuItem) {
        promptInstallUVCHelper(activateAfterInstall: true)
    }

    @objc private func menuToggleAudio(_ sender: NSMenuItem) {
        pipeline.setAudioEnabled(!pipeline.isAudioEnabled)
        cardMenu.reload()
    }

    @objc private func menuSelectAudioGain(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            pipeline.setAudioGainDb(n.doubleValue)
            cardMenu.reload()
        }
    }

    @objc private func menuToggleHud(_ sender: NSMenuItem) {
        setHudPinned(!hudPinned)
    }

    @objc private func menuSaveSample(_ sender: NSMenuItem) {
        pipeline.collector.saveManual { [weak self] msg in self?.showStatus(msg, force: true) }
    }

    @objc private func menuRevealLog(_ sender: NSMenuItem) {
        Log.shared.flush()
        let url = URL(fileURLWithPath: opts.log)
        if FileManager.default.fileExists(atPath: opts.log) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    @objc private func menuQuit(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    @objc private func menuRunBenchmark(_ sender: Any?) {
        runHardwareBenchmarkDialog()
    }

    private func runHardwareBenchmarkDialog() {
        guard !runningBenchmark && !installingHelper else { return }
        // Other apps on the GPU or CPU slow the test down, and it then advises a lower mode than this Mac can hold.
        window?.level = .normal
        NSApp.activate(ignoringOtherApps: true)
        let ask = NSAlert()
        ask.alertStyle = .informational
        ask.messageText = tr("开始测速？", "Start the benchmark?")
        ask.informativeText = tr("为了测得准确，请先退出占用显卡或 CPU 的应用：游戏、视频、录屏、本地 AI 模型、渲染，以及正在播放视频的浏览器标签页。\n\n测速约 3 秒，期间画面会停住。",
                                 "For a correct result, first quit apps that use the GPU or CPU heavily: games, video, screen recording, local AI models, renders, and browser tabs that play video.\n\nThe benchmark takes about 3 s. The picture stops while it runs.")
        ask.addButton(withTitle: tr("开始", "Start"))
        ask.addButton(withTitle: tr("取消", "Cancel"))
        let go = ask.runModal() == .alertFirstButtonReturn
        window?.level = desiredWindowLevel
        window?.makeKeyAndOrderFront(nil)
        guard go else { return }
        runningBenchmark = true
        cardMenu.reload()
        showStatus(tr("测速中，约 3 秒…", "Benchmarking, about 3 s…"), force: true)

        DispatchQueue.global(qos: .userInitiated).async {
            self.pipeline.setBenchmarkPaused(true)
            let result = runBenchmark { step in
                DispatchQueue.main.async { self.showStatus(step, force: true) }
            }
            self.pipeline.setBenchmarkPaused(false)

            DispatchQueue.main.async {
                self.runningBenchmark = false
                self.cardMenu.reload()
                self.window?.level = .normal
                NSApp.activate(ignoringOtherApps: true)

                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = tr("测速结果", "Benchmark Results")
                alert.informativeText = result.summary
                if result.preset != nil {
                    alert.addButton(withTitle: tr("应用推荐", "Apply"))
                    alert.addButton(withTitle: tr("保持不变", "Keep Current"))
                } else {
                    alert.addButton(withTitle: tr("好", "OK"))
                }

                let resp = alert.runModal()
                self.window?.level = self.desiredWindowLevel
                self.window?.makeKeyAndOrderFront(nil)

                if resp == .alertFirstButtonReturn, let rec = result.preset {
                    self.pipeline.applyRecommendedPreset(mode: rec.mode, maxWidth: rec.maxWidth)
                    self.cardMenu.reload()
                } else {
                    self.showStatus(tr("补帧：", "Interpolation: ") + self.pipeline.mode.title, force: true)
                }
            }
        }
    }

    private func locateBundledHelperInstaller() -> String? {
        let fm = FileManager.default
        if let resURL = Bundle.main.resourceURL {
            let p = resURL.appendingPathComponent("helper/install_uvc_helper.sh").path
            if fm.isExecutableFile(atPath: p) { return p }
        }
        let repoPath = (Bundle.main.bundleURL.deletingLastPathComponent().path as NSString).appendingPathComponent("tools/install_uvc_helper.sh")
        if fm.isExecutableFile(atPath: repoPath) { return repoPath }
        return nil
    }

    private func promptInstallUVCHelper(activateAfterInstall: Bool) {
        guard !installingHelper else { return }
        guard let installerPath = locateBundledHelperInstaller() else {
            showStatus(tr("找不到安装脚本", "Install script not found"), force: true)
            return
        }
        window?.level = .normal
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = tr("安装 USB 直读组件", "Install USB Helper")
        alert.informativeText = tr("用于 Realtek 0bda:0911 芯片的 10 Gbps 采集卡。macOS 驱动把每次读取切成 16 KB，4K60 会丢帧。\n\n组件装到 /usr/local/libexec/macap-uvc-helper，每次读 256 KB。安装需要管理员密码。",
                                   "For 10 Gbps capture cards with the Realtek 0bda:0911 chip. The macOS driver splits each read into 16 KB, so 4K60 drops frames.\n\nThe helper installs to /usr/local/libexec/macap-uvc-helper and reads 256 KB at a time. Installing asks for an admin password.")
        alert.addButton(withTitle: tr("安装", "Install"))
        alert.addButton(withTitle: tr("取消", "Cancel"))
        let choice = alert.runModal()
        guard choice == .alertFirstButtonReturn else {
            window?.level = desiredWindowLevel
            return
        }

        installingHelper = true
        cardMenu.reload()
        showStatus(tr("等待管理员授权…", "Waiting for admin approval…"), force: true)
        let user = NSUserName()
        let appleScript = """
        on run argv
            set installerPath to item 1 of argv
            set targetUser to item 2 of argv
            set cmd to quoted form of installerPath & " --user " & quoted form of targetUser
            do shell script cmd with administrator privileges
        end run
        """

        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", appleScript, installerPath, user]
            let errPipe = Pipe()
            p.standardOutput = FileHandle.nullDevice
            p.standardError = errPipe
            var ok = false
            var errMsg = ""
            do {
                try p.run()
                p.waitUntilExit()
                ok = (p.terminationStatus == 0)
                if !ok {
                    let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    errMsg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
            } catch {
                errMsg = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.installingHelper = false
                self.window?.level = self.desiredWindowLevel
                self.window?.makeKeyAndOrderFront(nil)
                if ok && RawUVCCapture.verifyHelperBinary(RawUVCCapture.installedHelperPath).ok {
                    Log.shared.line("uvc helper installed via GUI")
                    self.showStatus(tr("直读组件已安装", "USB helper installed"), force: true)
                    if activateAfterInstall && !self.pipeline.usingRawUSB {
                        self.pipeline.setRawUSBEnabled(true)
                    }
                } else if errMsg.contains("-128") || errMsg.localizedCaseInsensitiveContains("canceled") || errMsg.contains("取消") {
                    self.showStatus(tr("已取消安装", "Install canceled"), force: true)
                } else {
                    Log.shared.line("uvc helper GUI install failed: \(errMsg)")
                    self.showStatus(tr("安装失败，继续用系统采集", "Install failed. Staying on system capture"), force: true)
                }
                self.cardMenu.reload()
            }
        }
    }

    func begin() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            UpdateCheck.startAutomatic { [weak self] r in self?.offerUpdate(r, manual: false) }
        }
        if ProcessInfo.processInfo.environment["CI_HEADLESS"] == "1" {
            if opts.fileExplicit && opts.file.isEmpty { Log.shared.line("--file path is empty"); NSApp.terminate(nil); return }
            guard !opts.fileExplicit ? pipeline.start() : pipeline.startFile(opts.file) else { NSApp.terminate(nil); return }
            if let s = ProcessInfo.processInfo.environment["CI_TEST_MANUAL_AT"], let sec = Double(s), sec > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + sec) {
                    self.pipeline.collector.saveManual { Log.shared.line("headless manual notify: \($0)") }
                }
            }
            if opts.seconds > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + opts.seconds) { NSApp.terminate(nil) } }
            return
        }
        setupMainMenu()
        let screens = NSScreen.screens
        let named = opts.screenName.isEmpty ? nil : screens.first { $0.localizedName.localizedCaseInsensitiveContains(opts.screenName) }
        let external = screens.filter { CGDisplayIsBuiltin(displayID($0)) == 0 }.max { diagonal($0) < diagonal($1) }
        let automatic = opts.screenExplicit && screens.indices.contains(opts.screen) ? screens[opts.screen] : (external ?? NSScreen.main ?? screens[0])
        let screen = named ?? automatic
        activeScreen = screen
        Log.shared.line(String(format: "screen: %@ (%.0f mm diagonal, %.0fx%.0f px, %@)", screen.localizedName, diagonal(screen),
                               screen.frame.width * screen.backingScaleFactor, screen.frame.height * screen.backingScaleFactor,
                               named != nil ? "named" : (opts.screenExplicit ? "by index" : "chosen automatically")))

        let initialRect = defaultWindowedRect(on: screen)
        savedWindowedFrame = initialRect
        window = KeyWindow(contentRect: initialRect, styleMask: windowedStyleMask, backing: .buffered, defer: false, screen: screen)
        // A window made in code is released on close by default. The x button then leaves `window` dangling, and
        // applicationWillTerminate crashed on it (issue #1).
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 1.0)
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.title = "Macap"
        window.minSize = NSSize(width: 780, height: 540)
        window.delegate = self

        let view = ContentView(frame: NSRect(origin: .zero, size: initialRect.size))
        view.autoresizingMask = [.width, .height]
        view.buildContextMenu = { [weak self] in
            self?.buildPopupSettingsMenu() ?? NSMenu()
        }
        view.onDoubleClickBackground = { [weak self] in
            guard let self else { return }
            self.setBorderlessFullscreen(!self.isBorderlessFullscreen)
        }
        view.wantsLayer = true
        view.layer = CALayer()
        view.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 1.0).cgColor
        view.layer?.contentsScale = screen.backingScaleFactor
        pipeline.layer.contentsScale = screen.backingScaleFactor
        pipeline.layer.frame = view.bounds
        pipeline.updateDisplayTarget()
        pipeline.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(pipeline.layer)
        contentView = view
        window.contentView = view

        cardMenu.frame = view.bounds
        cardMenu.autoresizingMask = [.width, .height]
        cardMenu.items = makeMenuItems()
        view.addSubview(cardMenu)
        view.addSubview(statsPill)
        view.addSubview(settingsButton)
        view.addSubview(toast)
        settingsButton.onClick = { [weak self] in
            guard let self else { return }
            self.settingsButton.conceal()
            if self.pipeline.isStreaming && !self.menuOverVideo { self.toggleMenu(nil) }
        }
        window.acceptsMouseMovedEvents = true
        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] e in
            if let self, e.window === self.window, self.pipeline.isStreaming, !self.cardMenu.isOpen { self.settingsButton.reveal() }
            return e
        }

        if opts.fullscreen {
            setBorderlessFullscreen(true)
        } else {
            window.setFrame(initialRect, display: true)
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)

        pipeline.onStreamStateChange = { [weak self] active in
            guard let self else { return }
            if active && !self.streamActive {
                self.menuOverVideo = false
                self.showStatus(tr("按 P 打开设置", "Press P for settings") + "\u{3000}\u{3000}" + tr("动一下鼠标也能看到设置按钮", "Or move the mouse to show the Settings button"), force: true)
            }
            if !active { self.liveStats = nil }
            self.streamActive = active
            if !active { self.offerPendingUpdate() }
            self.updateMenuVisibility()
            // The player holds a controller, not the mouse, so macOS sees an idle user: keep the screen saver and display
            // sleep away while a picture plays.
            if active && self.keepAwake == nil {
                self.keepAwake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Showing the game picture")
            } else if !active, let a = self.keepAwake {
                ProcessInfo.processInfo.endActivity(a); self.keepAwake = nil
            }
        }
        pipeline.onStats = { [weak self] line in
            guard let self else { return }
            self.liveStats = line
            if self.pipeline.isStreaming { self.cardMenu.stats = line }
            self.updateStatsPill()
        }
        pipeline.onStatus = { [weak self] text in
            guard let self else { return }
            self.showStatus(text, force: true)
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.modifierFlags.contains(.command) {
                if (e.charactersIgnoringModifiers ?? "").lowercased() == "f" {
                    self.setBorderlessFullscreen(!self.isBorderlessFullscreen)
                    return nil
                }
                return e
            }
            if self.cardMenu.isOpen {
                switch e.keyCode {
                case 123: self.cardMenu.moveFocus(-1); return nil
                case 124: self.cardMenu.moveFocus(1); return nil
                case 125: self.cardMenu.moveOption(1); return nil
                case 126: self.cardMenu.moveOption(-1); return nil
                case 36, 76: self.cardMenu.activate(); return nil
                default: break
                }
            }
            let key = (e.charactersIgnoringModifiers ?? "").lowercased()
            if let digit = Int(key), Mode.byKey.indices.contains(digit - 1) {
                let m = Mode.byKey[digit - 1]
                self.pipeline.setMode(m)
                self.cardMenu.reload()
                return nil
            }
            switch key {
            case "q": NSApp.terminate(nil); return nil
            case "f": self.setBorderlessFullscreen(!self.isBorderlessFullscreen); return nil
            case "p": self.toggleMenu(nil); return nil
            case "m": self.popUpMenuOnWindow(); return nil
            case "b": self.runHardwareBenchmarkDialog(); return nil
            case "x": self.pipeline.toggleUpscale(); return nil
            case "u": self.toggleRawUSB(); return nil
            case "s":
                self.pipeline.collector.saveManual { [weak self] msg in self?.showStatus(msg, force: true) }
                return nil
            case "h":
                self.setHudPinned(!self.hudPinned)
                return nil
            default: break
            }
            if e.keyCode == 53 { // Esc: close the menu over a stream first, then leave fullscreen
                if self.pipeline.isStreaming && self.menuOverVideo {
                    self.menuOverVideo = false
                    self.updateMenuVisibility()
                    return nil
                }
                if self.isBorderlessFullscreen {
                    self.setBorderlessFullscreen(false)
                    return nil
                }
                return e
            }
            return e
        }
        attachDisplayLink(to: screen)
        if !opts.file.isEmpty {
            guard pipeline.startFile(opts.file) else { NSApp.terminate(nil); return }
            pipeline.onStreamStateChange?(true)
            showStatus(tr("补帧：", "Interpolation: ") + pipeline.mode.title, force: true)
        } else if pipeline.start() {
            showStatus(tr("补帧：", "Interpolation: ") + pipeline.mode.title, force: true)
        } else {
            updateMenuVisibility()
            pipeline.startWaitingForDevice()
        }
        if opts.openMenu {
            menuOverVideo = true
            updateMenuVisibility()
        }
        if opts.seconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + opts.seconds) { NSApp.terminate(nil) }
        }
        if opts.probeRestarts > 0 {
            // Does reopening the capture move the card between its delivery states (fixed ~28 ms vs drifting 6-24 ms)?
            Log.shared.line("probe: open 0")
            for k in 1...opts.probeRestarts {
                DispatchQueue.main.asyncAfter(deadline: .now() + 15.0 * Double(k)) { [weak self] in
                    Log.shared.line("probe: open \(k)")
                    self?.pipeline.restartCaptureForProbe()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 15.0 * Double(opts.probeRestarts + 1)) { NSApp.terminate(nil) }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
// AppKit would add its own "Enter Full Screen" and tab items to the View menu; Macap has its own fullscreen.
UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false])
NSWindow.allowsAutomaticWindowTabbing = false
app.setActivationPolicy(ProcessInfo.processInfo.environment["CI_HEADLESS"] == "1" ? .prohibited : .regular)
if let icon = Bundle.main.image(forResource: "AppIcon") { app.applicationIconImage = icon }   // Dock shows the icon even when Launch Services still caches an older build
app.run()
