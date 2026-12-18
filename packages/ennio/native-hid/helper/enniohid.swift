// enniohid — in-house host-side HID sender. Posts real touches and keys
// into the simulator through one of two transports, picked by the loaded
// CoreSimulator version (see section 2):
//   - dtuhid (CoreSimulator >= 1155.4, Xcode 27+): plain-XPC digitizer and
//     keyboard events to the guest's `dtuhidd`
//     (com.apple.coredevice.feature.remote.hid.digitizer). Those
//     CoreSimulator versions drop legacy Indigo input for every runtime.
//   - legacy (older): a digitizer Indigo message (struct + builder vendored
//     MIT from Meta's FBSimulatorControl, see indigo_touch.h) sent through
//     SimulatorKit's SimDeviceLegacyHIDClient.
// No external daemon either way.
//
// Why host-side, not in-process: synthesizing IOHIDEvents inside the
// injected dylib and posting them to UIApplication (_enqueueHIDEvent: /
// _handleHIDEvent:) does NOT work on the modern simulator — every
// variant was tried (senderID, IsDisplayIntegrated, Range/Touch fields,
// parent coords, Position masks, both delivery selectors) and a swizzle
// on -[UIApplication sendEvent:] proved zero touches reach UIKit. Sim
// touch input is gated to the host Indigo→backboard channel, so real
// touches must originate host-side via CoreSimulator.
//
// Stability posture: every private-API lookup below is guarded and
// die()s with a precise message — a future Xcode renaming a symbol
// fails loudly at spawn (the CLI surfaces the first non-"ready" line),
// never silently. The Indigo struct layout is vendored MIT source
// (battle-tested across Xcode versions in FBSimulatorControl), not a
// reverse-engineered guess. The send goes through the @objc-bridged
// sendWithMessage:freeWhenDone:completionQueue:completion: — the plain
// send(message:) variant does not flush. Wire size 0x140 (320),
// 2-payload digitizer form.
//
// Process model: persistent, one per UDID. The CLI feeds newline
// commands on stdin (down/move/up/key/ping/quit, normalized [0,1]
// top-left coords) and reads one "ok" line per command. SimulatorKit
// resolves via @rpath — the spawner sets DYLD_FRAMEWORK_PATH for this
// machine's DEVELOPER_DIR, since the prebuilt's baked rpath points at
// the build machine's Xcode path.
//
// Usage: enniohid <UDID>   (then newline cmds on stdin)

import Foundation

import Darwin
import ObjectiveC
import XPC

func die(_ m: String) -> Never {
    FileHandle.standardError.write((m + "\n").data(using: .utf8)!); exit(1)
}

let argv = CommandLine.arguments
guard argv.count >= 2 else { die("usage: enniohid <UDID>  (then newline cmds on stdin)") }
let udid = argv[1]

// ── 1. Resolve the SimDevice via CoreSimulator (ObjC runtime) ───────
guard let ctxClass = NSClassFromString("SimServiceContext") as? NSObject.Type else {
    die("SimServiceContext not found")
}
let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
    ?? "/Applications/Xcode.app/Contents/Developer"
var err: NSError?
let ctxSel = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
typealias CtxFn = @convention(c) (AnyObject, Selector, NSString, UnsafeMutablePointer<NSError?>?) -> AnyObject?
let ctx = unsafeBitCast(ctxClass.method(for: ctxSel), to: CtxFn.self)(
    ctxClass, ctxSel, devDir as NSString, &err)
guard let ctx else { die("serviceContext: \(String(describing: err))") }

let setSel = NSSelectorFromString("defaultDeviceSetWithError:")
typealias SetFn = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>?) -> AnyObject?
let deviceSet = unsafeBitCast((ctx as! NSObject).method(for: setSel), to: SetFn.self)(ctx, setSel, &err)
guard let deviceSet else { die("deviceSet: \(String(describing: err))") }

let byUDID = (deviceSet as AnyObject).value(forKey: "devicesByUDID") as? [NSObject: AnyObject] ?? [:]
var device: AnyObject?
for (k, v) in byUDID where (k.value(forKey: "UUIDString") as? String)?.uppercased() == udid.uppercased() {
    device = v; break
}
guard let dev = device else { die("device \(udid) not found among \(byUDID.count)") }
let state = (dev.value(forKey: "state") as? Int) ?? -1
FileHandle.standardError.write("device state=\(state) (3=booted)\n".data(using: .utf8)!)

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

// ── 2. Pick the transport ───────────────────────────────────────────
// From CoreSimulator 1155.4 (shipped with Xcode 27) the guest DROPS legacy
// Indigo input for the whole boot, whatever the runtime (26.x included):
// SimDeviceLegacyHIDClient still accepts every message and reports success,
// and nothing reaches the app. Those CoreSimulator versions inject the
// `dtuhidd` daemon into the guest instead; it takes touches and keys as plain
// XPC dictionaries on `com.apple.coredevice.feature.remote.hid.digitizer`,
// reached through the device's bootstrap namespace. The wire format follows
// Meta's idb (MIT, FBSimulatorControl/HID/DTUHIDModels.swift and
// XPC/SimulatorXPCConnection.swift). Older CoreSimulator keeps the legacy path.
//
// ENNIO_HID_TRANSPORT=legacy|dtuhid overrides the choice (diagnostics).
let firstDTUHIDCoreSimulator = "1155.4"
let coreSimulatorVersion: String? = {
    guard let cls = NSClassFromString("SimDevice") else { return nil }
    return Bundle(for: cls).infoDictionary?["CFBundleVersion"] as? String
}()
let transportOverride = ProcessInfo.processInfo.environment["ENNIO_HID_TRANSPORT"]
let useDTUHID: Bool = {
    if transportOverride == "legacy" { return false }
    if transportOverride == "dtuhid" { return true }
    guard let v = coreSimulatorVersion else { return false }
    return v.compare(firstDTUHIDCoreSimulator, options: .numeric) != .orderedAscending
}()
log("CoreSimulator \(coreSimulatorVersion ?? "?") → transport \(useDTUHID ? "dtuhid" : "legacy")")

// One-finger contact phase for dtuhidd: the first down starts the contact,
// every later down/move is a position, up ends it.
var contactDown = false

// ── 2a. DTUHID (CoreSimulator >= 1155.4) ────────────────────────────
let digitizerService = "com.apple.coredevice.feature.remote.hid.digitizer"
var dtuConnection: xpc_connection_t?

typealias EndpointFromPortFn = @convention(c) (mach_port_t, UInt64, UInt64) -> Unmanaged<AnyObject>?
typealias ConnectionFromEndpointFn = @convention(c) (xpc_object_t) -> Unmanaged<AnyObject>?
typealias EnableSim2HostFn = @convention(c) (xpc_connection_t) -> Void

func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let h = dlopen(nil, RTLD_NOW), let p = dlsym(h, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

/// Host XPC connection to a service inside the simulator: look its Mach port
/// up in the device's bootstrap namespace, wrap it with the private
/// `xpc_endpoint_create_mach_port_4sim`, and mark the connection
/// simulator-to-host (without that the service sees the peer but no payload).
func connectGuestService(_ name: String) -> xpc_connection_t? {
    guard let endpointFromPort = sym("xpc_endpoint_create_mach_port_4sim", EndpointFromPortFn.self),
          let connectionFromEndpoint = sym("xpc_connection_create_from_endpoint", ConnectionFromEndpointFn.self),
          let enableSim2Host = sym("xpc_connection_enable_sim2host_4sim", EnableSim2HostFn.self) else {
        log("dtuhid: _4sim XPC symbols not found"); return nil
    }
    let lookupSel = NSSelectorFromString("lookup:error:")
    guard (dev as AnyObject).responds(to: lookupSel) else { log("dtuhid: SimDevice has no lookup:error:"); return nil }
    typealias LookupFn = @convention(c) (AnyObject, Selector, NSString, UnsafeMutablePointer<NSError?>?) -> mach_port_t
    var lerr: NSError?
    let port = unsafeBitCast((dev as! NSObject).method(for: lookupSel), to: LookupFn.self)(dev, lookupSel, name as NSString, &lerr)
    guard port != mach_port_t(MACH_PORT_NULL) else {
        log("dtuhid: lookup \(name) failed: \(String(describing: lerr))"); return nil
    }
    guard let endpoint = endpointFromPort(port, 0, 0)?.takeRetainedValue() as? xpc_object_t,
          let conn = connectionFromEndpoint(endpoint)?.takeRetainedValue() as? xpc_connection_t else {
        log("dtuhid: could not build the XPC connection"); return nil
    }
    enableSim2Host(conn)
    return conn
}

/// The `dtuhidd` envelope: messageType / isBarrier / featureIdentifier / payload.
func dtuMessage(_ type: String, _ payload: xpc_object_t, barrier: Bool = false) -> xpc_object_t {
    let m = xpc_dictionary_create(nil, nil, 0)
    xpc_dictionary_set_string(m, "messageType", type)
    xpc_dictionary_set_bool(m, "isBarrier", barrier)
    xpc_dictionary_set_string(m, "featureIdentifier", digitizerService)
    xpc_dictionary_set_value(m, "payload", payload)
    return m
}

/// IndigoKeyboardButtonEvent: USB HID usage + HIDButtonState (1 down, 2 up).
func dtuKeyPayload(_ usage: UInt64, _ state: UInt64) -> xpc_object_t {
    let p = xpc_dictionary_create(nil, nil, 0)
    xpc_dictionary_set_uint64(p, "usageCode", usage)
    xpc_dictionary_set_uint64(p, "state", state)
    return p
}

/// dtuhidd is demand-launched and can be throttled after an early abort: a
/// lookup succeeds and every send is silently dropped. Prove a daemon answers
/// with a barrier (usage 0 = no key) before reporting ready; retry with backoff.
func connectDTUHID() -> xpc_connection_t? {
    for attempt in 1...5 {
        guard let conn = connectGuestService(digitizerService) else {
            // A simulator that is still booting has not registered the service yet.
            if attempt < 5 { sleep(2) }
            continue
        }
        xpc_connection_set_event_handler(conn) { ev in
            guard xpc_get_type(ev) == XPC_TYPE_ERROR else { return }
            let d = xpc_dictionary_get_string(ev, XPC_ERROR_KEY_DESCRIPTION).map { String(cString: $0) } ?? "?"
            if ev === XPC_ERROR_CONNECTION_INTERRUPTED {
                // dtuhidd restarted: XPC reconnects on the next send, but the
                // daemon forgot any contact in progress — start the next one.
                log("dtuhid: connection interrupted (\(d))")
                contactDown = false
            } else if ev === XPC_ERROR_CONNECTION_INVALID, dtuConnection != nil {
                // Every later send would be dropped silently. Exit so the CLI
                // respawns the helper (and reconnects) on its next command.
                log("dtuhid: connection invalidated (\(d)); exiting for a respawn")
                exit(3)
            }
        }
        xpc_connection_set_target_queue(conn, DispatchQueue(label: "ennio.dtuhid"))
        xpc_connection_resume(conn)
        let sem = DispatchSemaphore(value: 0)
        var answered = false
        xpc_connection_send_message_with_reply(conn, dtuMessage("IndigoKeyboardButtonEvent", dtuKeyPayload(0, 2), barrier: true),
                                               DispatchQueue.global()) { reply in
            answered = xpc_get_type(reply) != XPC_TYPE_ERROR
            sem.signal()
        }
        if sem.wait(timeout: .now() + 4) == .success && answered {
            usleep(200_000) // device-open tail after the first reply
            return conn
        }
        log("dtuhid: no answer to the liveness barrier (attempt \(attempt)/5)")
        xpc_connection_cancel(conn)
        if attempt < 5 { sleep(4) }
    }
    return nil
}

func dtuSend(_ m: xpc_object_t) {
    guard let c = dtuConnection else { return }
    xpc_connection_send_message(c, m)
    // Wait until XPC has handed it off so down/up stay ordered with the
    // CLI's own sleeps (a hold is timed between our replies).
    let sem = DispatchSemaphore(value: 0)
    xpc_connection_send_barrier(c) { sem.signal() }
    _ = sem.wait(timeout: .now() + 2)
}

// eventType: 0 start, 1 position, 2 end. Normalized top-left coords.
func dtuTouch(_ x: Double, _ y: Double, _ eventType: UInt64) {
    let pt = xpc_dictionary_create(nil, nil, 0)
    xpc_dictionary_set_double(pt, "x", x)
    xpc_dictionary_set_double(pt, "y", y)
    let p = xpc_dictionary_create(nil, nil, 0)
    xpc_dictionary_set_value(p, "pointOne", pt)
    xpc_dictionary_set_uint64(p, "eventType", eventType)
    xpc_dictionary_set_uint64(p, "edge", 0)
    xpc_dictionary_set_uint64(p, "target", 0)
    dtuSend(dtuMessage("IndigoDigitizerEvent", p))
}

// ── 2b. Legacy Indigo (CoreSimulator < 1155.4) ──────────────────────
var hid: AnyObject?
typealias SendFn = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, Bool, AnyObject?, AnyObject?) -> Void
let sendSel = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")
var sendImp: SendFn?

if useDTUHID {
    guard let c = connectDTUHID() else {
        die("dtuhid: \(digitizerService) did not answer; touches cannot be delivered on this CoreSimulator (\(coreSimulatorVersion ?? "?"))")
    }
    dtuConnection = c
    log("HID client ready (dtuhid)")
} else {
    guard let hidClass = NSClassFromString("SimulatorKit.SimDeviceLegacyHIDClient") as? NSObject.Type
            ?? NSClassFromString("_TtC12SimulatorKit24SimDeviceLegacyHIDClient") as? NSObject.Type else {
        die("SimDeviceLegacyHIDClient class not found")
    }
    let initSel = NSSelectorFromString("initWithDevice:error:")
    let alloced = hidClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
    typealias InitFn = @convention(c) (AnyObject, Selector, AnyObject, UnsafeMutablePointer<NSError?>?) -> AnyObject?
    guard let h = unsafeBitCast(alloced.method(for: initSel), to: InitFn.self)(alloced, initSel, dev, &err) else {
        die("HID client init: \(String(describing: err))")
    }
    // (the @objc name of SimDeviceLegacyHIDClient's send; the simple Swift
    // send(message:) variant doesn't flush.)
    guard (h as AnyObject).responds(to: sendSel) else { die("no sendWithMessage selector") }
    hid = h
    sendImp = unsafeBitCast((h as! NSObject).method(for: sendSel), to: SendFn.self)
    log("HID client ready (legacy)")
}

// direction: 1 = touch maintained (down + moves), 2 = up.
func post(_ x: Double, _ y: Double, _ direction: Int32) {
    if useDTUHID {
        if direction == 2 {
            dtuTouch(x, y, 2); contactDown = false
        } else {
            dtuTouch(x, y, contactDown ? 1 : 0); contactDown = true
        }
        return
    }
    var size: Int = 0
    guard let h = hid, let send = sendImp, let msg = ennio_indigo_touch(x, y, direction, &size) else { return }
    send(h, sendSel, UnsafeMutableRawPointer(msg), true, nil, nil)
}

// Keyboard key event. dir 1=down 2=up.
func postKey(_ keyCode: Int32, _ direction: Int32) {
    if useDTUHID {
        dtuSend(dtuMessage("IndigoKeyboardButtonEvent", dtuKeyPayload(UInt64(keyCode), UInt64(direction))))
        return
    }
    guard let h = hid, let send = sendImp, let msg = ennio_indigo_key(keyCode, direction) else { return }
    send(h, sendSel, UnsafeMutableRawPointer(msg), true, nil, nil)
}

// ── 4. Persistent command loop. One line per command on stdin:
//        down <xNorm> <yNorm>
//        move <xNorm> <yNorm>
//        up   <xNorm> <yNorm>
//        ping
//      Coordinates are normalized [0,1], top-left origin. Each command
//      replies "ok\n" on stdout so the CLI can pipeline + await.
// ─────────────────────────────────────────────────────────────────
let out = FileHandle.standardOutput
func reply(_ s: String) { out.write((s + "\n").data(using: .utf8)!) }
log("ready")
reply("ready")

while let line = readLine(strippingNewline: true) {
    let parts = line.split(separator: " ").map(String.init)
    guard let op = parts.first else { continue }
    switch op {
    case "down", "move":
        if parts.count >= 3, let x = Double(parts[1]), let y = Double(parts[2]) { post(x, y, 1) }
        reply("ok")
    case "up":
        if parts.count >= 3, let x = Double(parts[1]), let y = Double(parts[2]) { post(x, y, 2) }
        reply("ok")
    case "key":
        // key <usage> <dir>   dir 1=down 2=up
        if parts.count >= 3, let u = Int32(parts[1]), let d = Int32(parts[2]) { postKey(u, d) }
        reply("ok")
    case "ping":
        reply("ok")
    case "quit":
        reply("ok"); exit(0)
    default:
        reply("err unknown")
    }
}
exit(0)
