import CoreBluetooth
import Foundation
import Observation
import OSLog
import PadCore

private let log = Logger(subsystem: "local.walkingpad", category: "ble")  // id kept from the old name
private extension Data {
  var hex: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
}

/// BLE connection to the pad. All callbacks arrive on the main queue.
@Observable
final class Pad: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
  enum State { case off, scanning, connecting, connected, unsupported }
  enum Kind: String { case kingsmith, ftms }

  private(set) var state = State.off
  private(set) var found: [CBPeripheral] = []  // every named device
  private(set) var likelyPads: Set<UUID> = []  // advertise a pad service or have a pad-ish name
  private(set) var name = ""
  private(set) var live = Reading()
  private(set) var recordingSince: Date?
  private(set) var paused = false
  var target = 2.0  // km/h the user wants
  @ObservationIgnored var onSession: (Session) -> Void = { _ in }

  @ObservationIgnored private var central: CBCentralManager?
  @ObservationIgnored private var peripheral: CBPeripheral?
  @ObservationIgnored private var kind: Kind?
  @ObservationIgnored private var tx: CBCharacteristic?
  @ObservationIgnored private var queue: [Data] = []
  @ObservationIgnored private var pendingSpeed: Data?
  @ObservationIgnored private var speedAfterStart: Double?
  @ObservationIgnored private var recorder = Recorder(device: "", proto: "")
  @ObservationIgnored private var timer: Timer?
  @ObservationIgnored private var lastRx: [String: Data] = [:]
  @ObservationIgnored private var lastTx: Data?
  @ObservationIgnored private var commanded: (speed: Double, at: Date)?  // our last speed command, until reached
  @ObservationIgnored private var retried = false

  override init() {
    super.init()
    central = CBCentralManager(delegate: self, queue: nil)
  }

  // MARK: controls

  func start(speed: Double) {
    retried = false
    queue += kind == .kingsmith ? [KingSmith.start] : [FTMS.requestControl, FTMS.start]
    speedAfterStart = speed  // sent once the belt reports running (KingSmith ignores it during countdown)
  }

  func stop() {
    retried = false
    queue += kind == .kingsmith ? [KingSmith.stop] : [FTMS.stop]
  }

  func setSpeed(_ kmh: Double) {
    retried = false
    pendingSpeed = kind == .kingsmith ? KingSmith.speed(kmh) : FTMS.speed(kmh)  // coalesces rapid taps
    commanded = (kmh, .now)
  }

  /// Ends a paused session now instead of waiting for standby or the pause timeout.
  func endSession() {
    if let s = recorder.finish() { onSession(s) }
    sync()
  }

  /// Nudges the target by `delta` km/h, clamped to 0.5…max speed and rounded to 0.1.
  func change(by delta: Double) {
    let maxSpeed = UserDefaults.standard.object(forKey: "maxSpeed") as? Double ?? 6
    target = min(max(((target + delta) * 10).rounded() / 10, 0.5), maxSpeed)
    setSpeed(target)
  }

  func connect(_ p: CBPeripheral) {
    central?.stopScan()
    peripheral = p
    p.delegate = self
    name = p.name ?? "Treadmill"
    state = .connecting
    central?.connect(p)
  }

  func forget() {
    UserDefaults.standard.removeObject(forKey: "pad")
    let p = peripheral
    peripheral = nil  // so didDisconnect doesn't reconnect
    if let p { central?.cancelPeripheralConnection(p) }
    scan()
  }

  private func scan() {
    found = []
    state = .scanning
    central?.scanForPeripherals(withServices: nil)
  }

  /// KingSmith drops commands sent closer than ~0.6 s apart, so everything goes through one tick.
  private func tick() {
    guard let peripheral, let tx else { return }
    if let s = recorder.check() { onSession(s) }  // pause timeout, even if the pad goes quiet
    sync()
    let next: Data?
    if !queue.isEmpty {
      next = queue.removeFirst()
    } else if let s = pendingSpeed {
      next = s
      pendingSpeed = nil
    } else {
      next = kind == .kingsmith ? KingSmith.askStats : nil  // FTMS pushes data by itself
    }
    guard let next else { return }
    let type: CBCharacteristicWriteType = tx.properties.contains(.write) ? .withResponse : .withoutResponse
    if next != KingSmith.askStats {
      log.notice("tx \(next.hex, privacy: .public) (\(type == .withResponse ? "with" : "without", privacy: .public) response)")
    }
    lastTx = next
    peripheral.writeValue(next, for: tx, type: type)
  }

  private func sync() {
    live = recorder.live
    recordingSince = recorder.sessionStart
    paused = recorder.isPaused
  }

  // MARK: CBCentralManagerDelegate

  func centralManagerDidUpdateState(_ c: CBCentralManager) {
    guard c.state == .poweredOn else {
      state = .off
      return
    }
    // a pending connect to a known pad never times out: it connects whenever the pad turns on
    if let id = UserDefaults.standard.string(forKey: "pad").flatMap(UUID.init(uuidString:)),
      let p = c.retrievePeripherals(withIdentifiers: [id]).first
    {
      connect(p)
    } else {
      scan()
    }
  }

  func centralManager(
    _ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber
  ) {
    guard let name = p.name, !found.contains(p) else { return }
    found.append(p)
    let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map(\.uuidString)
    let padName = name.range(of: "walking|ks-|kingsmith|gymstick|treadmill", options: [.regularExpression, .caseInsensitive]) != nil
    if padName || services.contains(where: { [KingSmith.service, FTMS.service].contains($0) }) {
      likelyPads.insert(p.identifier)
      log.notice("candidate \(name, privacy: .public) services \(services, privacy: .public)")
    }
  }

  func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
    UserDefaults.standard.set(p.identifier.uuidString, forKey: "pad")
    p.discoverServices([CBUUID(string: KingSmith.service), CBUUID(string: FTMS.service)])
  }

  func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
    scan()
  }

  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
    timer?.invalidate()
    tx = nil
    kind = nil
    queue = []
    pendingSpeed = nil
    commanded = nil
    if let s = recorder.finish() { onSession(s) }
    sync()
    live = Reading()
    if p == peripheral {
      state = .connecting
      c.connect(p)  // reconnect when the pad comes back
    }
  }

  // MARK: CBPeripheralDelegate

  func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
    let services = p.services ?? []
    // prefer KingSmith's own protocol when both exist: their FTMS support is often partial
    guard
      let s = services.first(where: { $0.uuid.uuidString == KingSmith.service })
        ?? services.first(where: { $0.uuid.uuidString == FTMS.service })
    else {
      state = .unsupported
      return
    }
    kind = s.uuid.uuidString == KingSmith.service ? .kingsmith : .ftms
    p.discoverCharacteristics(nil, for: s)
  }

  func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
    guard let kind else { return }
    let (rx, txID) =
      kind == .kingsmith
      ? ([KingSmith.notify], KingSmith.write)
      : ([FTMS.treadmillData, FTMS.controlPoint], FTMS.controlPoint)
    for c in s.characteristics ?? [] {
      if rx.contains(c.uuid.uuidString) { p.setNotifyValue(true, for: c) }
      if c.uuid.uuidString == txID { tx = c }
    }
    guard let tx else {
      state = .unsupported
      return
    }
    log.notice("connected \(self.name, privacy: .public) via \(kind.rawValue, privacy: .public), tx properties \(tx.properties.rawValue)")
    // keep the recorder across reconnects: it remembers what was already reported (no double counting)
    if recorder.device != name || recorder.proto != kind.rawValue {
      recorder = Recorder(device: name, proto: kind.rawValue)
    }
    recorder.pauseTimeout = (UserDefaults.standard.object(forKey: "pauseMinutes") as? Double ?? 10) * 60
    queue = kind == .kingsmith ? [KingSmith.manualMode] : []  // FTMS: request control once indications are on
    state = .connected
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
  }

  func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
    log.notice("notify \(c.uuid.uuidString, privacy: .public) on: \(c.isNotifying) \(error?.localizedDescription ?? "", privacy: .public)")
    // the pad silently ignores Request Control sent before we listen for its answer
    if c.uuid.uuidString == FTMS.controlPoint, c.isNotifying { queue.insert(FTMS.requestControl, at: 0) }
  }

  func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
    if let error { log.error("write to \(c.uuid.uuidString, privacy: .public) failed: \(error.localizedDescription, privacy: .public)") }
  }

  func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
    guard let data = c.value else { return }
    if lastRx[c.uuid.uuidString] != data {  // log changes only; KingSmith repeats every 0.7 s
      lastRx[c.uuid.uuidString] = data
      log.notice("rx \(c.uuid.uuidString, privacy: .public): \(data.hex, privacy: .public)")
    }
    // FTMS control point answer: 80 <opcode> <result>, result 01 ok, 05 control not permitted
    if c.uuid.uuidString == FTMS.controlPoint, data.count >= 3, data[0] == 0x80 {
      if data[2] == 0x01 {
        retried = false
      } else if data[2] == 0x05, !retried, let rejected = lastTx, rejected != FTMS.requestControl {
        retried = true  // once: regain control and resend
        queue.insert(contentsOf: [FTMS.requestControl, rejected], at: 0)
      }
    }
    let reading: Reading? =
      switch c.uuid.uuidString {
      case KingSmith.notify: KingSmith.parse(data)
      case FTMS.treadmillData: FTMS.parse(data)
      default: nil  // control point acks
      }
    guard let reading else { return }
    if let s = recorder.feed(reading) { onSession(s) }
    sync()
    // target follows the pad's real speed (remote, pad buttons, joining mid-walk), except while
    // the pad ramps towards our own command (given up after 10 s, e.g. if the pad caps the speed)
    if live.running == true, let v = live.speed, v > 0 {
      if let c = commanded, abs(v - c.speed) > 0.05, Date.now.timeIntervalSince(c.at) < 10 {
        // still ramping
      } else {
        commanded = nil
        target = (v * 10).rounded() / 10
      }
    }
    if live.running == true, let speed = speedAfterStart {
      speedAfterStart = nil
      setSpeed(speed)
    }
  }
}
