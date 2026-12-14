import Foundation
import CoreBluetooth
import AVFoundation
import UIKit
import Security

// "ג'וניור רכב" — native core.
// Everything that must work while the phone is locked lives here (BLE, ELM327, thresholds,
// voice alerts, outbox to the Junior server). JavaScript is only the setup/status screen.
// SAFETY: read-only. Every byte to the car goes through `send()`, which enforces a frozen allowlist.

final class JuniorCarCore: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
  static let shared = JuniorCarCore()

  // ---------- constants ----------
  static let serverURL = URL(string: "https://glvdqdsxcwhynyljdjbm.supabase.co/functions/v1/junior")!
  static let restoreId = "junior.car.central"
  private static let allowPatterns = [
    "^AT(Z|I|E0|L0|S0|H[01]|AT1|SP[06]|DPN|RV)$",
    "^01([0-9A-F]{2}){1,6}[1-9A-F]?$",
    "^0[37A]$",
    "^0902$",
  ]
  private static let allow: [NSRegularExpression] = allowPatterns.map { try! NSRegularExpression(pattern: $0) }
  static func allowed(_ cmd: String) -> Bool {
    let r = NSRange(location: 0, length: (cmd as NSString).length)
    return allow.contains { $0.firstMatch(in: cmd, options: [], range: r) != nil }
  }

  enum Phase: String { case off, parked, connecting, initializing, armed, trip, idle }

  // ---------- state ----------
  let q = DispatchQueue(label: "junior.car.core")
  private var central: CBCentralManager?
  private var periph: CBPeripheral?
  private var writeChar: CBCharacteristic?
  private var notifyChar: CBCharacteristic?
  private var writeType: CBCharacteristicWriteType = .withResponse
  private(set) var phase: Phase = .off
  private var booted = false
  private var scanning = false
  private var seen: [UUID: [String: Any]] = [:]
  var listener: ((String, [String: Any]) -> Void)?

  // command engine
  private var rx = ""
  private var pendingCmd: String?
  private var pendingDone: ((String?) -> Void)?
  private var pendingTimer: DispatchWorkItem?
  private var initialized = false
  private var protocolReady = false
  private var multiPid = true

  // armed / trip
  private var armedStart = Date.distantPast
  private var armedProbes = 0
  private var tripStart = Date.distantPast
  private var lastData = Date.distantPast
  private var nextRpm = Date.distantPast, nextCoolant = Date.distantPast, nextVolt = Date.distantPast
  private var nextMil = Date.distantPast, nextDtc = Date.distantPast
  private var lowSince: Date?
  private var coolantBuf: [Double] = [], voltBuf: [Double] = []
  private var coolantHist: [(Date, Double)] = []
  private var rpm: Double = -1, speed: Double = -1, coolant: Double = -999, volt: Double = -1
  private var mil: Bool?
  private var maxCoolant = -999.0, minVolt = 99.0, maxVolt = 0.0
  private var condSince: [String: Date] = [:]
  private var lastAlert: [String: Date] = [:]
  private var obdLostSent = false
  private var warmupChecked = false
  private var tripDtcs: [String] = []
  private var supportedPids: [Int] = []

  // ---------- config (overridable from JS / OTA, persisted) ----------
  struct Cfg: Codable {
    var coolWarn = 108.0, coolWarnSecs = 60.0
    var coolCrit = 115.0, coolCritSecs = 10.0, coolRisePerMin = 8.0
    var chargeLow = 13.0, chargeLowSecs = 120.0
    var chargeCrit = 12.5, chargeCritSecs = 60.0
    var overVolt = 15.0, overVoltSecs = 60.0, overVolt2 = 15.5, overVolt2Secs = 15.0
    var restLow = 12.4
    var voltShadowTrips = 10
    var tripRpm = 400.0, tripVolt = 13.2
    var endVolt = 12.9, endSecs = 120.0
    var graceSecs = 60.0
    var testRpm = false
    var voiceMode = "voicePrompt"   // or "spokenAudio"
    var paceMs = 700.0
  }
  private(set) var cfg = Cfg()

  // ---------- boot ----------
  func boot() {
    q.async {
      if self.booted { return }
      self.booted = true
      if let d = UserDefaults.standard.data(forKey: "jc_cfg"), let c = try? JSONDecoder().decode(Cfg.self, from: d) { self.cfg = c }
      self.central = CBCentralManager(delegate: self, queue: self.q, options: [
        CBCentralManagerOptionRestoreIdentifierKey: Self.restoreId,
        CBCentralManagerOptionShowPowerAlertKey: false,
      ])
      self.log("boot")
    }
  }

  private var savedId: UUID? {
    get { UserDefaults.standard.string(forKey: "jc_periph").flatMap(UUID.init(uuidString:)) }
    set { UserDefaults.standard.set(newValue?.uuidString, forKey: "jc_periph") }
  }

  // ---------- public API (called from the module / intent) ----------
  func arm(reason: String) {
    boot()
    q.async {
      self.log("arm: \(reason)")
      self.event("intent", "info", ["reason": reason, "phase": self.phase.rawValue])
      if let p = self.periph, p.state == .connected, self.writeChar != nil {
        if self.phase == .idle || self.phase == .armed { self.enterArmed() }
      } else {
        self.connectSaved()
      }
    }
  }

  func startScan() {
    q.async {
      guard let c = self.central, c.state == .poweredOn else { self.log("scan: bluetooth not ready"); return }
      self.seen = [:]
      self.scanning = true
      c.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
      self.log("scan started")
      self.q.asyncAfter(deadline: .now() + 20) { self.stopScanQ() }
    }
  }
  func stopScan() { q.async { self.stopScanQ() } }
  private func stopScanQ() {
    if scanning { central?.stopScan(); scanning = false; log("scan stopped") }
  }

  func choose(_ id: String) {
    q.async {
      guard let u = UUID(uuidString: id) else { return }
      self.stopScanQ()
      self.savedId = u
      if let adv = self.seen[u] { self.diag(["kind": "adv", "adv": adv]) }
      self.log("chosen \(id)")
      self.connectSaved()
    }
  }

  func forget() {
    q.async {
      if let p = self.periph { self.central?.cancelPeripheralConnection(p) }
      self.savedId = nil; self.periph = nil
      self.setPhase(.off)
    }
  }

  func setConfig(_ json: String) {
    q.async {
      guard let d = json.data(using: .utf8) else { return }
      // merge: start from current, overwrite given keys
      var cur = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self.cfg))) as? [String: Any] ?? [:]
      if let patch = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { for (k, v) in patch { cur[k] = v } }
      if let merged = try? JSONSerialization.data(withJSONObject: cur), let c = try? JSONDecoder().decode(Cfg.self, from: merged) {
        self.cfg = c
        UserDefaults.standard.set(merged, forKey: "jc_cfg")
        self.log("config updated")
      }
    }
  }

  func testAlert(_ kind: String) { q.async { _ = self.say(kind) } }

  func statusDict() -> [String: Any] {
    return q.sync {
      [
        "phase": phase.rawValue,
        "bt": central.map { $0.state.rawValue } ?? -1,
        "device": savedId?.uuidString ?? "",
        "paired": token() != nil,
        "rpm": rpm, "speed": speed, "coolant": coolant, "volt": volt,
        "mil": mil.map { $0 ? 1 : 0 } ?? -1,
        "tripsDone": UserDefaults.standard.integer(forKey: "jc_trips"),
        "outbox": outbox().count,
        "supported": supportedPids,
        "cfg": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(cfg))) ?? [:],
      ]
    }
  }

  func logLines() -> [String] { q.sync { logBuf } }

  // ---------- pairing with the Junior server ----------
  func pair(code: String, done: @escaping (Bool, String) -> Void) {
    var req = URLRequest(url: Self.serverURL)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["pair_code": code])
    URLSession.shared.dataTask(with: req) { data, resp, err in
      let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
      if let tok = obj["token"] as? String, tok.hasPrefix("jr_") {
        Self.keychainSet(tok)
        self.q.async { self.event("conn", "info", ["paired": true]); self.flush() }
        done(true, "")
      } else {
        done(false, (obj["error"] as? String) ?? err?.localizedDescription ?? "error")
      }
    }.resume()
  }

  // ---------- BLE ----------
  func centralManagerDidUpdateState(_ c: CBCentralManager) {
    log("bt state \(c.state.rawValue)")
    emitStatus()
    if c.state == .poweredOn { connectSaved() } else if phase != .off { setPhase(.parked) }
  }

  func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
    log("restore")
    if let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = ps.first {
      periph = p
      p.delegate = self
      if p.state == .connected { setupServices(p) }
    }
  }

  private func connectSaved() {
    guard let c = central, c.state == .poweredOn, let id = savedId else { return }
    if periph == nil || periph?.identifier != id {
      periph = c.retrievePeripherals(withIdentifiers: [id]).first
    }
    guard let p = periph else { log("saved device not found"); return }
    p.delegate = self
    if p.state == .connected {
      if writeChar == nil { setupServices(p) }
      return
    }
    if p.state != .connecting {
      c.connect(p, options: nil)   // pending connect: never times out, wakes us when the dongle powers up
      log("connect pending")
    }
    if phase == .off || phase == .idle { setPhase(.parked) }
  }

  func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData adv: [String: Any], rssi: NSNumber) {
    let name = p.name ?? (adv[CBAdvertisementDataLocalNameKey] as? String) ?? ""
    var a: [String: Any] = ["name": name, "rssi": rssi.intValue]
    if let s = adv[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] { a["services"] = s.map { $0.uuidString } }
    if let m = adv[CBAdvertisementDataManufacturerDataKey] as? Data { a["mfg"] = m.map { String(format: "%02X", $0) }.joined() }
    seen[p.identifier] = a
    let up = name.uppercased()
    let likely = up.contains("KONNWEI") || up.contains("OBD") || up.contains("ELM") || up.contains("VLINK") || up.contains("V-LINK") || up.contains("VGATE") || up.contains("IOS")
    var body = a
    body["id"] = p.identifier.uuidString
    body["likely"] = likely
    listener?("onDevice", body)
  }

  func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
    log("connected")
    setPhase(.connecting)
    setupServices(p)
  }

  func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
    log("connect failed: \(error?.localizedDescription ?? "")")
    q.asyncAfter(deadline: .now() + 2) { self.connectSaved() }
  }

  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
    log("disconnected")
    let wasTrip = phase == .trip
    writeChar = nil; notifyChar = nil; initialized = false
    failPending()
    if wasTrip {
      if !obdLostSent { obdLostSent = true; alert("obd_lost", "warn", [:], voice: true) }
      endTrip(reason: "disconnect")
    }
    setPhase(.parked)
    connectSaved()   // re-arm the pending connect
  }

  private func setupServices(_ p: CBPeripheral) {
    p.delegate = self
    p.discoverServices(nil)
  }

  func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
    guard let svcs = p.services else { return }
    for s in svcs { p.discoverCharacteristics(nil, for: s) }
  }

  func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
    guard let chars = s.characteristics else { return }
    // pick a notify + write pair; prefer the known ELM327 families (FFF0, FFE0, 18F0, E7810A71)
    let preferred = ["FFF0", "FFE0", "18F0", "E7810A71-73AE-499D-8C15-FAA9AEF0C3F2"]
    let isPreferred = preferred.contains { s.uuid.uuidString.uppercased().hasPrefix($0) }
    var n: CBCharacteristic? = nil, w: CBCharacteristic? = nil
    for ch in chars {
      if n == nil, ch.properties.contains(.notify) || ch.properties.contains(.indicate) { n = ch }
      if w == nil, ch.properties.contains(.write) || ch.properties.contains(.writeWithoutResponse) { w = ch }
    }
    guard let nn = n, let ww = w else { return }
    if writeChar != nil && !isPreferred { return }
    notifyChar = nn; writeChar = ww
    writeType = ww.properties.contains(.write) ? .withResponse : .withoutResponse
    p.setNotifyValue(true, for: nn)
    diag(["kind": "gatt", "service": s.uuid.uuidString, "notify": nn.uuid.uuidString, "write": ww.uuid.uuidString])
  }

  func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
    guard ch == notifyChar, ch.isNotifying else { return }
    log("notify on")
    initElm()
  }

  func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
    guard let d = ch.value, let s = String(data: d, encoding: .ascii) else { return }
    rx += s.replacingOccurrences(of: "\0", with: "")
    if let i = rx.firstIndex(of: ">") {
      let resp = String(rx[..<i])
      rx = String(rx[rx.index(after: i)...])
      finishPending(resp)
    }
  }

  // ---------- command engine ----------
  private func send(_ cmd: String, timeout: Double = 2.5, _ done: @escaping (String?) -> Void) {
    guard Self.allowed(cmd) else { log("BLOCKED \(cmd)"); done(nil); return }
    guard let p = periph, let w = writeChar, p.state == .connected, pendingDone == nil else { done(nil); return }
    rx = ""
    pendingCmd = cmd; pendingDone = done
    let t = DispatchWorkItem { [weak self] in self?.finishPending(nil) }
    pendingTimer = t
    q.asyncAfter(deadline: .now() + timeout, execute: t)
    let bytes = Array((cmd + "\r").utf8)
    var i = 0
    while i < bytes.count {
      let chunk = Data(bytes[i..<min(i + 20, bytes.count)])
      p.writeValue(chunk, for: w, type: writeType)
      i += 20
    }
  }
  private func finishPending(_ resp: String?) {
    pendingTimer?.cancel(); pendingTimer = nil
    let d = pendingDone; pendingDone = nil; pendingCmd = nil
    d?(resp)
  }
  private func failPending() { finishPending(nil) }

  private func runSeq(_ cmds: [(String, Double)], _ done: @escaping ([String?]) -> Void) {
    var out: [String?] = []
    func step(_ i: Int) {
      if i >= cmds.count { done(out); return }
      send(cmds[i].0, timeout: cmds[i].1) { r in out.append(r); step(i + 1) }
    }
    step(0)
  }

  private func initElm() {
    setPhase(.initializing)
    runSeq([("ATZ", 3), ("ATE0", 1.5), ("ATL0", 1), ("ATS0", 1), ("ATH1", 1), ("ATAT1", 1), ("ATSP6", 1.5), ("ATI", 1)]) { r in
      let ver = (r.last ?? nil)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      self.initialized = r.first != nil
      self.diag(["kind": "init", "ati": ver, "ok": r.map { $0 == nil ? "x" : "ok" }])
      self.log("init done \(ver)")
      self.event("conn", "info", ["ver": ver])
      self.enterArmed()
    }
  }

  // ---------- state machine ----------
  private func setPhase(_ p: Phase) {
    if phase == p { return }
    phase = p
    log("phase \(p.rawValue)")
    emitStatus()
  }

  private func enterArmed() {
    setPhase(.armed)
    armedStart = Date(); armedProbes = 0
    armedLoop()
  }

  private func armedLoop() {
    guard phase == .armed else { return }
    if Date().timeIntervalSince(armedStart) > 180 || armedProbes >= 9 {
      setPhase(.idle)   // engine not running: go silent so the dongle can sleep
      return
    }
    armedProbes += 1
    send("ATRV", timeout: 1.5) { r in
      if let v = r.flatMap(Self.parseVolt) {
        self.volt = v
        if self.armedProbes == 1 { self.checkRest(v) }
        if v >= self.cfg.tripVolt { self.startTrip("volt"); return }
      }
      let probeRpm = self.armedProbes == 1 || self.armedProbes % 4 == 0
      if probeRpm {
        self.send("010C", timeout: 4) { r2 in
          if let r2 = r2, let live = Self.decode01(r2), let rp = live["rpm"], rp > self.cfg.tripRpm { self.startTrip("rpm"); return }
          self.q.asyncAfter(deadline: .now() + 5) { self.armedLoop() }
        }
      } else {
        self.q.asyncAfter(deadline: .now() + 5) { self.armedLoop() }
      }
    }
  }

  private func checkRest(_ v: Double) {
    let day = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
    if v > 6, v < cfg.restLow, UserDefaults.standard.string(forKey: "jc_rest_day") != day {
      UserDefaults.standard.set(day, forKey: "jc_rest_day")
      event("battery_rest_low", "warn", ["value": v, "unit": "V"], said: true)
    }
  }

  private func startTrip(_ why: String) {
    setPhase(.trip)
    tripStart = Date(); lastData = Date()
    coolantBuf = []; voltBuf = []; coolantHist = []; condSince = [:]
    maxCoolant = -999; minVolt = 99; maxVolt = 0
    obdLostSent = false; warmupChecked = false; tripDtcs = []; lowSince = nil
    nextRpm = Date(); nextCoolant = Date(); nextVolt = Date(); nextMil = Date(); nextDtc = Date().addingTimeInterval(20)
    event("trip_start", "info", ["why": why])
    playChime()
    if !protocolReady {
      send("0100", timeout: 10) { r in
        if let r = r, let live = Self.decode01(r) { _ = live; self.supportedPids = Self.lastSupported; self.protocolReady = true }
        self.send("0120", timeout: 3) { r2 in
          if let r2 = r2 { _ = Self.decode01(r2); self.supportedPids = Self.lastSupported }
          self.send("ATDPN", timeout: 1.5) { dp in
            self.diag(["kind": "pids", "supported": self.supportedPids, "dpn": dp ?? ""])
            self.tripLoop()
          }
        }
      }
    } else { tripLoop() }
  }

  private func tripLoop() {
    guard phase == .trip else { return }
    let now = Date()
    var cmd = ""
    var kind = ""
    if now >= nextDtc { cmd = "03"; kind = "dtc" }
    else if now >= nextCoolant { cmd = "0105"; kind = "live"; nextCoolant = now.addingTimeInterval(5) }
    else if now >= nextVolt { cmd = "ATRV"; kind = "volt"; nextVolt = now.addingTimeInterval(5) }
    else if now >= nextMil { cmd = "0101"; kind = "live"; nextMil = now.addingTimeInterval(60) }
    else if now >= nextRpm { cmd = multiPid ? "010C0D" : "010C"; kind = "live"; nextRpm = now.addingTimeInterval(3) }
    if cmd.isEmpty {
      q.asyncAfter(deadline: .now() + 0.5) { self.tripLoop() }
      return
    }
    if kind == "dtc" {
      nextDtc = now.addingTimeInterval(600)
      readDtcs { self.pace() }
      return
    }
    send(cmd, timeout: 3) { r in
      self.handle(cmd: cmd, kind: kind, resp: r)
      self.pace()
    }
  }
  private func pace() { q.asyncAfter(deadline: .now() + cfg.paceMs / 1000) { self.tripLoop() } }

  private func handle(cmd: String, kind: String, resp: String?) {
    let now = Date()
    if kind == "volt" {
      if let v = resp.flatMap(Self.parseVolt) { volt = median(&voltBuf, v); minVolt = min(minVolt, volt); maxVolt = max(maxVolt, volt); lastData = now }
    } else if let r = resp {
      if r.contains("?") && cmd.count > 4 { multiPid = false }
      if let live = Self.decode01(r) {
        lastData = now
        if let x = live["rpm"] { rpm = x }
        if let x = live["speed"] { speed = x }
        if let x = live["coolant"] { coolant = median(&coolantBuf, x); maxCoolant = max(maxCoolant, coolant); coolantHist.append((now, coolant)); coolantHist = coolantHist.filter { now.timeIntervalSince($0.0) <= 75 } }
        if let m = live["mil"] {
          let on = m > 0.5
          if mil == false && on { alert("mil_on", "warn", [:], voice: true); nextDtc = now }
          mil = on
        }
      } else if r.uppercased().contains("NO DATA") && cmd.hasPrefix("010C") { rpm = 0 }
    }
    evaluate(now)
    emitStatus()
  }

  private func median(_ buf: inout [Double], _ v: Double) -> Double {
    buf.append(v); if buf.count > 5 { buf.removeFirst(buf.count - 5) }
    let s = buf.sorted(); return s[s.count / 2]
  }

  private func held(_ key: String, _ cond: Bool, _ secs: Double, _ now: Date) -> Bool {
    if !cond { condSince[key] = nil; return false }
    let since = condSince[key] ?? now
    condSince[key] = since
    return now.timeIntervalSince(since) >= secs
  }

  private func evaluate(_ now: Date) {
    let inGrace = now.timeIntervalSince(tripStart) < cfg.graceSecs
    // end of trip: engine off (rpm 0 / no data) AND low voltage for endSecs
    let engineOff = rpm <= 0 && volt > 0 && volt < cfg.endVolt
    if held("end", engineOff, cfg.endSecs, now) { endTrip(reason: "engine_off"); return }
    if now.timeIntervalSince(lastData) > 120 && !obdLostSent { obdLostSent = true; alert("obd_lost", "warn", [:], voice: true) }
    if inGrace { return }
    if cfg.testRpm && rpm > 2500 { alert("test", "info", ["value": rpm, "unit": "rpm"], voice: true, cooldown: 60) }
    // coolant
    if coolant > -100 {
      var rising = false
      if coolant > 100, let first = coolantHist.first(where: { now.timeIntervalSince($0.0) >= 55 }) { rising = coolant - first.1 >= cfg.coolRisePerMin }
      if held("ccrit", coolant >= cfg.coolCrit, cfg.coolCritSecs, now) || rising {
        alert("coolant_crit", "critical", ["value": coolant, "unit": "°C"], voice: true)
      } else if held("cwarn", coolant >= cfg.coolWarn, cfg.coolWarnSecs, now) {
        alert("coolant_warn", "warn", ["value": coolant, "unit": "°C"], voice: true)
      }
      if !warmupChecked && now.timeIntervalSince(tripStart) > 900 {
        warmupChecked = true
        if coolant < 75 { event("warmup_slow", "info", ["value": coolant, "unit": "°C"], said: true) }
      }
    }
    // charging (shadow for the first N trips: logged only, no voice)
    if volt > 0 && rpm > 600 {
      let shadow = UserDefaults.standard.integer(forKey: "jc_trips") < cfg.voltShadowTrips
      func v(_ kind: String, _ sev: String, _ cond: Bool, _ secs: Double) {
        if held(kind, cond, secs, now) {
          if shadow { alert(kind, "info", ["value": volt, "unit": "V", "shadow": true], voice: false, cooldown: 1800) }
          else { alert(kind, sev, ["value": volt, "unit": "V"], voice: true) }
        }
      }
      v("charge_crit", "critical", volt < cfg.chargeCrit, cfg.chargeCritSecs)
      v("charge_low", "warn", volt < cfg.chargeLow, cfg.chargeLowSecs)
      v("overvolt", "warn", volt > cfg.overVolt2, cfg.overVolt2Secs)
      v("overvolt", "warn", volt > cfg.overVolt, cfg.overVoltSecs)
    }
  }

  private func readDtcs(_ done: @escaping () -> Void) {
    send("03", timeout: 4) { r in
      var codes = r.map(Self.decodeDtcs) ?? []
      self.send("07", timeout: 4) { r2 in
        codes += r2.map(Self.decodeDtcs) ?? []
        let known = Set(UserDefaults.standard.stringArray(forKey: "jc_known_dtc") ?? [])
        let fresh = Array(Set(codes).subtracting(known)).sorted()
        UserDefaults.standard.set(Array(known.union(codes)), forKey: "jc_known_dtc")
        if !fresh.isEmpty {
          self.tripDtcs += fresh
          let mis = fresh.filter { $0.hasPrefix("P030") }
          if !mis.isEmpty { self.alert("misfire", "critical", ["codes": mis], voice: true) }
          self.alert("dtc_new", "warn", ["codes": fresh], voice: mis.isEmpty)
        }
        done()
      }
    }
  }

  private func endTrip(reason: String) {
    guard phase == .trip else { return }
    let n = UserDefaults.standard.integer(forKey: "jc_trips") + 1
    UserDefaults.standard.set(n, forKey: "jc_trips")
    event("trip_end", "info", [
      "reason": reason, "mins": Int(Date().timeIntervalSince(tripStart) / 60),
      "maxCoolant": maxCoolant, "minVolt": minVolt, "maxVolt": maxVolt, "dtcs": tripDtcs, "trip": n,
    ])
    rpm = -1; speed = -1
    setPhase(.idle)   // stay connected, send nothing, let the dongle sleep
  }

  // ---------- alerts ----------
  private func alert(_ kind: String, _ sev: String, _ data: [String: Any], voice: Bool, cooldown: Double? = nil) {
    let now = Date()
    let cd = cooldown ?? (sev == "critical" ? 300 : 900)
    if let last = lastAlert[kind], now.timeIntervalSince(last) < cd { return }
    lastAlert[kind] = now
    let said = voice ? say(kind) : false
    event(kind, sev, data, said: said)
  }

  static let phrases: [String: String] = [
    "coolant_warn": "המנוע מתחמם. תעקוב אחרי מד החום.",
    "coolant_crit": "המנוע חם מדי. תעצור בצד בבטחה ותכבה את המנוע.",
    "mil_on": "נדלקה נורת מנוע. שלחתי פרטים לטלגרם.",
    "dtc_new": "יש קוד תקלה חדש ברכב. הפרטים בטלגרם.",
    "misfire": "יש מיספייר במנוע. תיסע בעדינות ותבדוק במוסך בהקדם.",
    "charge_low": "האלטרנטור לא טוען. תכבה צרכנים מיותרים ותיסע למוסך.",
    "charge_crit": "מתח הטעינה נמוך מאוד. הרכב עלול לכבות, תמצא מקום לעצור.",
    "overvolt": "מתח הטעינה גבוה מדי. כדאי לבדוק את הווסת במוסך.",
    "obd_lost": "הקשר עם הרכב אבד.",
    "test": "בדיקה. ג'וניור רכב מחובר ושומע את המנוע.",
    "start": "ג'וניור רכב מחובר.",
  ]

  private var player: AVAudioPlayer?
  private let synth = AVSpeechSynthesizer()

  private func activateAudio() -> Bool {
    let s = AVAudioSession.sharedInstance()
    do {
      let mode: AVAudioSession.Mode = cfg.voiceMode == "spokenAudio" ? .spokenAudio : .voicePrompt
      try s.setCategory(.playback, mode: mode, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
      try s.setActive(true)
      return true
    } catch { log("audio session: \(error.localizedDescription)"); return false }
  }
  private func deactivateAudio() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  /// Plays the prerecorded Hebrew clip for `kind` (bundled jc_<kind>.mp3); falls back to on-device speech.
  @discardableResult func say(_ kind: String) -> Bool {
    guard activateAudio() else { return false }
    if let url = Bundle.main.url(forResource: "jc_\(kind)", withExtension: "mp3"), let p = try? AVAudioPlayer(contentsOf: url) {
      player = p; p.delegate = self; p.volume = 1.0
      if p.play() { log("said \(kind)"); return true }
    }
    guard let text = Self.phrases[kind] else { deactivateAudio(); return false }
    let u = AVSpeechUtterance(string: text)
    u.voice = AVSpeechSynthesisVoice(language: "he-IL")
    synth.delegate = self
    synth.speak(u)
    log("spoke \(kind) (tts)")
    return true
  }
  private func playChime() { _ = say("start") }

  func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) { q.async { self.deactivateAudio() } }
  func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { q.async { self.deactivateAudio() } }

  // ---------- events + outbox ----------
  private func event(_ kind: String, _ sev: String, _ data: [String: Any], said: Bool = false) {
    var box = outbox()
    box.append(["id": UUID().uuidString.lowercased(), "ts": ISO8601DateFormatter().string(from: Date()), "kind": kind, "sev": sev, "said": said, "data": data])
    if box.count > 300 { box.removeFirst(box.count - 300) }
    saveOutbox(box)
    listener?("onLog", ["line": "event \(kind) \(sev)"])
    flush()
  }

  private var diagBox: [[String: Any]] = []
  private func diag(_ d: [String: Any]) { diagBox.append(d); flush() }

  private func outbox() -> [[String: Any]] {
    guard let d = UserDefaults.standard.data(forKey: "jc_outbox"), let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
    return a
  }
  private func saveOutbox(_ a: [[String: Any]]) {
    if let d = try? JSONSerialization.data(withJSONObject: a) { UserDefaults.standard.set(d, forKey: "jc_outbox") }
  }

  private var flushing = false
  private func flush() {
    guard !flushing, let tok = token() else { return }
    let box = Array(outbox().prefix(50))
    let dg = diagBox
    if box.isEmpty && dg.isEmpty { return }
    flushing = true
    diagBox = []
    var req = URLRequest(url: Self.serverURL, timeoutInterval: 8)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["token": tok, "mode": "car", "events": box, "diag": dg])
    var bg: UIBackgroundTaskIdentifier = .invalid
    DispatchQueue.main.async { bg = UIApplication.shared.beginBackgroundTask(withName: "jc_flush") { UIApplication.shared.endBackgroundTask(bg) } }
    URLSession.shared.dataTask(with: req) { data, resp, _ in
      self.q.async {
        self.flushing = false
        let ok = (resp as? HTTPURLResponse)?.statusCode == 200
        if ok, let d = data, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let acc = o["accepted"] as? [String] {
          let set = Set(acc)
          self.saveOutbox(self.outbox().filter { !set.contains(($0["id"] as? String) ?? "") })
          if self.outbox().count > 0 { self.q.asyncAfter(deadline: .now() + 1) { self.flush() } }
        } else {
          self.diagBox = dg + self.diagBox
          self.q.asyncAfter(deadline: .now() + 30) { self.flush() }
        }
        DispatchQueue.main.async { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }
      }
    }.resume()
  }

  // ---------- keychain (readable after first unlock, so background wakes can send) ----------
  private static let kcService = "junior.car", kcAccount = "token"
  static func keychainSet(_ v: String) {
    let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: kcService, kSecAttrAccount as String: kcAccount]
    SecItemDelete(base as CFDictionary)
    var add = base
    add[kSecValueData as String] = v.data(using: .utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }
  func token() -> String? {
    let qd: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.kcService, kSecAttrAccount as String: Self.kcAccount, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var out: AnyObject?
    guard SecItemCopyMatching(qd as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
    return String(data: d, encoding: .utf8)
  }

  // ---------- log ----------
  private var logBuf: [String] = []
  private func log(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date()).suffix(9)) \(s)"
    logBuf.append(line)
    if logBuf.count > 400 { logBuf.removeFirst(logBuf.count - 400) }
    listener?("onLog", ["line": line])
  }
  private func emitStatus() { listener?("onStatus", ["phase": phase.rawValue, "rpm": rpm, "coolant": coolant, "volt": volt]) }

  // ---------- ELM327 parsing ----------
  static func parseVolt(_ r: String) -> Double? {
    let t = r.uppercased().replacingOccurrences(of: " ", with: "")
    guard let m = t.range(of: #"\d{1,2}(\.\d{1,2})?V"#, options: .regularExpression) else { return nil }
    return Double(t[m].dropLast())
  }

  /// Hex lines -> per-ECU messages (ISO-TP reassembled). Handles headers on/off and spaces.
  static func messages(_ raw: String) -> [[UInt8]] {
    var lines: [String] = []
    for l0 in raw.uppercased().components(separatedBy: CharacterSet(charactersIn: "\r\n")) {
      var l = l0.trimmingCharacters(in: .whitespaces)
      if l.hasPrefix("SEARCHING") { l = l.replacingOccurrences(of: #"^SEARCHING\.*\s*"#, with: "", options: .regularExpression) }
      let c = l.replacingOccurrences(of: " ", with: "")
      if c.isEmpty { continue }
      if c.range(of: #"^[0-9A-F]:[0-9A-F]+$"#, options: .regularExpression) != nil || c.range(of: #"^[0-9A-F]+$"#, options: .regularExpression) != nil { lines.append(c) }
    }
    func bytes(_ h: Substring) -> [UInt8] {
      var out: [UInt8] = []; var i = h.startIndex
      while i < h.endIndex, h.index(after: i) < h.endIndex { let j = h.index(i, offsetBy: 2); out.append(UInt8(h[i..<j], radix: 16) ?? 0); i = j }
      return out
    }
    let hdr: (String) -> Int = { l in (l.hasPrefix("7E") && l.count % 2 == 1) ? 3 : (l.hasPrefix("18DAF1") ? 8 : 0) }
    if !lines.isEmpty && lines.allSatisfy({ hdr($0) > 0 }) {
      var order: [String] = []
      var byEcu: [String: (len: Int, data: [UInt8], single: [UInt8]?)] = [:]
      for l in lines {
        let h = hdr(l), ecu = String(l.prefix(h)), b = bytes(l.dropFirst(h))
        guard !b.isEmpty else { continue }
        let pci = b[0] >> 4
        var e = byEcu[ecu] ?? (0, [], nil)
        if byEcu[ecu] == nil { order.append(ecu) }
        if pci == 0 { e.single = Array(b.dropFirst().prefix(Int(b[0] & 0x0f))) }
        else if pci == 1, b.count > 1 { e.len = (Int(b[0] & 0x0f) << 8) | Int(b[1]); e.data = Array(b.dropFirst(2)) }
        else if pci == 2 { e.data += b.dropFirst() }
        byEcu[ecu] = e
      }
      return order.compactMap { k in byEcu[k].map { $0.single ?? Array($0.data.prefix($0.len)) } }
    }
    var out: [[UInt8]] = []
    for l in lines {
      if let r = l.range(of: #"^[0-9A-F]:"#, options: .regularExpression) { out.append(bytes(l[r.upperBound...])) }
      else if l.count == 3 { continue }
      else { out.append(bytes(Substring(l))) }
    }
    return out
  }

  static var lastSupported: [Int] = []
  /// Mode 01 decode (multi-PID). Prefers the engine ECU (7E8) when headers are on.
  static func decode01(_ raw: String) -> [String: Double]? {
    let lens: [UInt8: Int] = [0x00: 4, 0x01: 4, 0x04: 1, 0x05: 1, 0x0b: 1, 0x0c: 2, 0x0d: 1, 0x0f: 1, 0x10: 2, 0x11: 1, 0x1f: 2, 0x20: 4, 0x21: 2, 0x2f: 1, 0x31: 2, 0x40: 4, 0x42: 2, 0x46: 1]
    var out: [String: Double] = [:]
    for d in messages(raw) where d.first == 0x41 {
      var i = 1
      while i < d.count {
        let pid = d[i]
        guard let n = lens[pid], i + 1 + n <= d.count else { break }
        let A = Double(d[i + 1]), B = n > 1 ? Double(d[i + 2]) : 0
        switch pid {
        case 0x00, 0x20, 0x40:
          let mask = (UInt32(d[i + 1]) << 24) | (UInt32(d[i + 2]) << 16) | (UInt32(d[i + 3]) << 8) | UInt32(d[i + 4])
          for b in 0..<32 where mask & (1 << (31 - UInt32(b))) != 0 { let p = Int(pid) + b + 1; if !lastSupported.contains(p) { lastSupported.append(p) } }
          out["supported"] = 1
        case 0x01: out["mil"] = (d[i + 1] & 0x80) != 0 ? 1 : 0; out["dtcCount"] = Double(d[i + 1] & 0x7f)
        case 0x05: out["coolant"] = A - 40
        case 0x0c: out["rpm"] = (256 * A + B) / 4
        case 0x0d: out["speed"] = A
        case 0x42: out["ecuVolt"] = (256 * A + B) / 1000
        default: break
        }
        i += 1 + n
      }
      if !out.isEmpty { break }   // first responding ECU with data wins (7E8 comes first)
    }
    return out.isEmpty ? nil : out
  }

  static func decodeDtcs(_ raw: String) -> [String] {
    var codes: [String] = []
    for d in messages(raw) where d.first == 0x43 || d.first == 0x47 {
      let body = Array(d.dropFirst(2))   // CAN: mode + count byte
      var i = 0
      while i + 1 < body.count {
        let a = body[i], b = body[i + 1]
        if !(a == 0 && b == 0) {
          let sys = Array("PCBU")[Int(a >> 6)]
          codes.append("\(sys)\((a >> 4) & 3)\(String(a & 0x0f, radix: 16).uppercased())\(String(format: "%02X", b))")
        }
        i += 2
      }
    }
    return codes
  }
}
