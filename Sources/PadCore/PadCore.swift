import Foundation

/// What one BLE notification told us. nil = not in this packet.
public struct Reading: Equatable, Sendable {
  public var running: Bool?
  public var standby: Bool?  // pad went to standby: the session is over
  public var speed: Double?  // km/h
  public var elapsed: Int?  // s, the pad's own walking-time counter
  public var distanceKm: Double?
  public var steps: Int?
  public var kcal: Int?
  public var heartRate: Int?

  public init(
    running: Bool? = nil, standby: Bool? = nil, speed: Double? = nil, elapsed: Int? = nil, distanceKm: Double? = nil,
    steps: Int? = nil, kcal: Int? = nil, heartRate: Int? = nil
  ) {
    self.running = running
    self.standby = standby
    self.speed = speed
    self.elapsed = elapsed
    self.distanceKm = distanceKm
    self.steps = steps
    self.kcal = kcal
    self.heartRate = heartRate
  }

  mutating func merge(_ o: Reading) {
    running = o.running ?? running
    standby = o.standby ?? standby
    speed = o.speed ?? speed
    elapsed = o.elapsed ?? elapsed
    distanceKm = o.distanceKm ?? distanceKm
    steps = o.steps ?? steps
    kcal = o.kcal ?? kcal
    heartRate = o.heartRate ?? heartRate
  }
}

/// KingSmith protocol (WalkingPad A1/R1/C2 and most rebrands), as reverse-engineered by ph4-walkingpad.
public enum KingSmith {
  public static let service = "FE00", notify = "FE01", write = "FE02"

  static func cmd(_ sub: UInt8, _ value: UInt8) -> Data {
    Data([0xF7, 0xA2, sub, value, UInt8((0xA2 + Int(sub) + Int(value)) % 256), 0xFD])
  }
  public static let askStats = cmd(0, 0)
  public static let manualMode = cmd(2, 1)
  public static let start = cmd(4, 1)
  public static let stop = cmd(1, 0)
  public static func speed(_ kmh: Double) -> Data { cmd(1, UInt8(clamping: Int((kmh * 10).rounded()))) }

  public static func parse(_ data: Data) -> Reading? {
    let b = [UInt8](data)
    guard b.count >= 14, b[0] == 0xF8, b[1] == 0xA2 else { return nil }
    func u24(_ i: Int) -> Int { Int(b[i]) << 16 | Int(b[i + 1]) << 8 | Int(b[i + 2]) }
    // b[2] belt state: 0 idle, 1 running, 5 standby, 9 starting
    return Reading(
      running: b[2] == 1, standby: b[2] == 5, speed: Double(b[3]) / 10, elapsed: u24(5),
      distanceKm: Double(u24(8)) / 100, steps: u24(11))
  }
}

/// Bluetooth Fitness Machine Service (standard treadmill profile).
public enum FTMS {
  public static let service = "1826", treadmillData = "2ACD", controlPoint = "2AD9"

  public static let requestControl = Data([0x00])
  public static let start = Data([0x07])
  public static let stop = Data([0x08, 0x02])  // "pause": like the pad's own button, keeps its counters
  public static func speed(_ kmh: Double) -> Data {
    let v = UInt16(clamping: Int((kmh * 100).rounded()))
    return Data([0x02, UInt8(v & 0xFF), UInt8(v >> 8)])
  }

  public static func parse(_ data: Data) -> Reading? {
    let b = [UInt8](data)
    guard b.count >= 2 else { return nil }
    let flags = Int(b[0]) | Int(b[1]) << 8
    var i = 2
    func has(_ bit: Int) -> Bool { flags & (1 << bit) != 0 }
    func take(_ n: Int) -> Int? {  // little-endian unsigned
      guard i + n <= b.count else { return nil }
      defer { i += n }
      return (0..<n).reduce(0) { $0 | Int(b[i + $1]) << (8 * $1) }
    }
    var r = Reading()
    if !has(0) { r.speed = take(2).map { Double($0) / 100 } }  // bit 0 set = "more data", no speed
    if has(1) { _ = take(2) }  // average speed
    if has(2) { r.distanceKm = take(3).map { Double($0) / 1000 } }
    if has(3) { _ = take(4) }  // inclination + ramp angle
    if has(4) { _ = take(4) }  // elevation gain
    if has(5) { _ = take(1) }  // instantaneous pace
    if has(6) { _ = take(1) }  // average pace
    if has(7) {
      r.kcal = take(2).flatMap { $0 == 0xFFFF ? nil : $0 }
      _ = take(3)  // per hour, per minute
    }
    if has(8) { r.heartRate = take(1).flatMap { $0 == 0 ? nil : $0 } }
    if has(9) { _ = take(1) }  // metabolic equivalent
    if has(10) { r.elapsed = take(2) }
    if has(11) { _ = take(2) }  // remaining time
    if has(12) { _ = take(4) }  // force on belt + power
    if has(13) { r.steps = take(3) }  // not in the FTMS spec: KingSmith's step counter
    r.running = r.speed.map { $0 > 0 }
    return r
  }
}

public struct Session: Codable, Equatable, Sendable {
  public var start: Date
  public var end: Date
  public var active: TimeInterval  // walking time, pauses excluded
  public var distanceKm: Double?
  public var steps: Int?
  public var kcal: Int?
  public var maxSpeed: Double
  public var avgHeartRate: Int?
  public var device: String
  public var proto: String

  public var duration: TimeInterval { active }
  public var paused: TimeInterval { max(0, end.timeIntervalSince(start) - active) }
  public var avgSpeed: Double? { distanceKm.map { active > 0 ? $0 / (active / 3600) : 0 } }

  /// Dynatrace business event payload.
  public var bizevent: [String: Any] {
    let iso = ISO8601DateFormatter()
    var e: [String: Any] = [
      "event.type": "walkingpad.session",
      "event.provider": "treadmate",
      "timestamp": iso.string(from: end),
      "session.id": "\(device)-\(Int(start.timeIntervalSince1970))",
      "session.start": iso.string(from: start),
      "session.end": iso.string(from: end),
      "duration_s": Int(active),
      "paused_s": Int(paused),
      "max_speed_kmh": maxSpeed,
      "device.name": device,
      "protocol": proto,
    ]
    if let distanceKm { e["distance_km"] = (distanceKm * 1000).rounded() / 1000 }
    if let avgSpeed { e["avg_speed_kmh"] = (avgSpeed * 100).rounded() / 100 }
    if let steps { e["steps"] = steps }
    if let kcal { e["kcal"] = kcal }
    if let avgHeartRate { e["avg_heart_rate"] = avgHeartRate }
    return e
  }
}

/// Turns a stream of readings into sessions, like the pad itself: stopping the belt pauses,
/// the session ends on standby, disconnect (pad off) or after `pauseTimeout` without walking.
public struct Recorder {
  public private(set) var live = Reading()
  public private(set) var sessionStart: Date?
  public var minDuration: TimeInterval = 30  // walking time; drops accidental starts
  public var pauseTimeout: TimeInterval = 600  // fallback for pads that never report standby
  public let device: String, proto: String
  private var base = Reading(), last = Reading()
  private var carry = Reading()  // last counters of the previous session, if the pad didn't reset since
  private var maxSpeed = 0.0, hrSum = 0, hrCount = 0
  private var active: TimeInterval = 0
  private var runningSince: Date?  // start of the current walking stretch
  private var lastRunning: Date?

  public var isPaused: Bool { sessionStart != nil && runningSince == nil }

  public init(device: String, proto: String) {
    self.device = device
    self.proto = proto
  }

  /// Returns the finished session when it ends.
  public mutating func feed(_ r: Reading, at now: Date = .now) -> Session? {
    live.merge(r)
    guard live.running == true else {
      if let rs = runningSince {  // belt just stopped: pause
        active += now.timeIntervalSince(rs)
        runningSince = nil
        lastRunning = now
      }
      return r.standby == true ? finish(at: now) : check(at: now)
    }
    if sessionStart == nil {
      // The pad counts per walk. If its clock kept going since our last session (we ended it by
      // timeout but the pad didn't), subtract what we already reported; otherwise take its totals
      // as is, which also covers joining a walk that started before the app connected.
      if let c = carry.elapsed, let e = live.elapsed, e >= c { base = carry } else { base = Reading() }
      let walked = delta(live.elapsed, base.elapsed) ?? 0
      sessionStart = now.addingTimeInterval(-TimeInterval(walked))  // ponytail: ignores pauses before connect
    }
    if runningSince == nil { runningSince = now }
    last = live
    maxSpeed = max(maxSpeed, live.speed ?? 0)
    if let hr = r.heartRate {
      hrSum += hr
      hrCount += 1
    }
    return nil
  }

  /// Ends a session that has been paused longer than `pauseTimeout`. Call periodically.
  public mutating func check(at now: Date = .now) -> Session? {
    guard isPaused, let lr = lastRunning, now.timeIntervalSince(lr) >= pauseTimeout else { return nil }
    return finish(at: now)
  }

  /// Ends the session now (standby, timeout or connection lost).
  public mutating func finish(at now: Date = .now) -> Session? {
    guard let start = sessionStart else { return nil }
    if let rs = runningSince { active += now.timeIntervalSince(rs) }
    let end = runningSince == nil ? (lastRunning ?? now) : now
    let active = delta(last.elapsed, base.elapsed).map(TimeInterval.init) ?? active  // pad clock wins
    carry = last
    defer {
      sessionStart = nil
      runningSince = nil
      lastRunning = nil
      self.active = 0
      maxSpeed = 0
      hrSum = 0
      hrCount = 0
    }
    guard active >= minDuration else { return nil }
    // `last` = final reading while running; stop packets may already carry zeroed counters
    return Session(
      start: start, end: end, active: active,
      distanceKm: delta(last.distanceKm, base.distanceKm),
      steps: delta(last.steps, base.steps),
      kcal: delta(last.kcal, base.kcal),
      maxSpeed: maxSpeed,
      avgHeartRate: hrCount > 0 ? hrSum / hrCount : nil,
      device: device, proto: proto)
  }
}

/// Device counters may be cumulative (subtract the baseline) or reset at start (counter < baseline → take as is).
func delta<T: Numeric & Comparable>(_ a: T?, _ b: T?) -> T? {
  guard let a else { return nil }
  let b = b ?? 0
  return a >= b ? a - b : a
}
