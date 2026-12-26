// Self-check for the protocol parsers and session recorder: `swift run padcheck`
// (plain asserts: the Command Line Tools ship without the Swift Testing macro plugin)
import Foundation
import PadCore

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  if !ok { print("FAIL line \(line): \(what)"); exit(1) }
}

check([UInt8](KingSmith.start) == [0xF7, 0xA2, 0x04, 0x01, 0xA7, 0xFD], "kingsmith start checksum")
check([UInt8](KingSmith.speed(3.0)) == [0xF7, 0xA2, 0x01, 0x1E, 0xC1, 0xFD], "kingsmith speed checksum")

// running, 3.0 km/h, manual, 300 s, 1.25 km, 1500 steps
let ks = KingSmith.parse(Data([0xF8, 0xA2, 1, 30, 1, 0, 1, 0x2C, 0, 0, 125, 0, 0x05, 0xDC, 30, 0, 0, 0, 0xFD]))
check(ks == Reading(running: true, standby: false, speed: 3.0, elapsed: 300, distanceKm: 1.25, steps: 1500), "kingsmith status: \(String(describing: ks))")
check(KingSmith.parse(Data([0xF8, 0xA7, 0])) == nil, "kingsmith ignores other packets")

// FTMS flags: distance (bit 2) + elapsed time (bit 10); speed 3.00, 1250 m, 600 s
let ft = FTMS.parse(Data([0x04, 0x04, 0x2C, 0x01, 0xE2, 0x04, 0x00, 0x58, 0x02]))
check(ft?.speed == 3.0 && ft?.distanceKm == 1.25 && ft?.elapsed == 600 && ft?.running == true, "ftms data: \(String(describing: ft))")
check(FTMS.parse(Data([0x01, 0x00]))?.running == nil, "ftms 'more data' packet must not count as stopped")
// real packet from a KS-HD-Z1E: speed 3.50, 1030 m, 72 kcal, 1090 s, 1567 steps (bit 13, KingSmith extension)
let real = FTMS.parse(Data([0x84, 0x24, 0x5E, 0x01, 0x06, 0x04, 0x00, 0x48, 0x00, 0x00, 0x00, 0x00, 0x42, 0x04, 0x1F, 0x06, 0x00]))
check(real == Reading(running: true, speed: 3.5, elapsed: 1090, distanceKm: 1.03, steps: 1567, kcal: 72), "KS-HD-Z1E packet: \(String(describing: real))")
check([UInt8](FTMS.speed(3.5)) == [0x02, 0x5E, 0x01], "ftms speed cmd")

var rec = Recorder(device: "pad", proto: "kingsmith")
let t0 = Date(timeIntervalSince1970: 100_000)
// app connects 15 min into a walk: take the pad's totals, backdate the start
check(rec.feed(Reading(running: true, speed: 2, elapsed: 900, distanceKm: 1.0, steps: 1500), at: t0) == nil, "no session while running")
check(rec.sessionStart == t0 - 900, "start backdated to pad clock")
_ = rec.feed(Reading(running: true, speed: 4, elapsed: 1500, distanceKm: 1.6, steps: 2400), at: t0 + 600)
// stop pauses (zeroed counters in the stop packet must not matter)
check(rec.feed(Reading(running: false, speed: 0, elapsed: 0, distanceKm: 0, steps: 0), at: t0 + 600) == nil, "stop only pauses")
check(rec.isPaused, "paused after stop")
// standby ends it; end = when walking stopped
let s = rec.feed(Reading(running: false, standby: true), at: t0 + 700)
check(s?.distanceKm == 1.6 && s?.steps == 2400 && s?.maxSpeed == 4, "session: \(String(describing: s))")
check(s?.duration == 1500 && s?.start == t0 - 900 && s?.end == t0 + 600, "pad clock duration")
check(s?.bizevent["event.type"] as? String == "walkingpad.session", "bizevent type")
check((try? JSONSerialization.data(withJSONObject: s!.bizevent)) != nil, "bizevent serializes")

// app timeout ended the session but the pad kept counting: no double counting
var rc = Recorder(device: "pad", proto: "kingsmith")
rc.pauseTimeout = 60
_ = rc.feed(Reading(running: true, speed: 3, elapsed: 0, distanceKm: 0), at: t0)
_ = rc.feed(Reading(running: true, speed: 3, elapsed: 600, distanceKm: 0.5), at: t0 + 600)
_ = rc.feed(Reading(running: false, speed: 0), at: t0 + 600)
check(rc.check(at: t0 + 700)?.distanceKm == 0.5, "first part by timeout")
_ = rc.feed(Reading(running: true, speed: 3, elapsed: 600, distanceKm: 0.5), at: t0 + 800)
_ = rc.feed(Reading(running: true, speed: 3, elapsed: 900, distanceKm: 0.8), at: t0 + 1100)
let s2 = rc.finish(at: t0 + 1100)
check(s2?.duration == 300 && abs((s2?.distanceKm ?? 0) - 0.3) < 1e-9, "second part only: \(String(describing: s2))")

// pause + resume stays one session; timeout ends it, pause time excluded from duration
var rp = Recorder(device: "pad", proto: "ftms")
rp.pauseTimeout = 600
_ = rp.feed(Reading(running: true, speed: 3, distanceKm: 0), at: t0)
_ = rp.feed(Reading(running: false, speed: 0), at: t0 + 600)
check(rp.check(at: t0 + 900) == nil, "pause shorter than timeout keeps session")
_ = rp.feed(Reading(running: true, speed: 3, distanceKm: 0.5), at: t0 + 900)
_ = rp.feed(Reading(running: true, speed: 3, distanceKm: 1.0), at: t0 + 1500)
_ = rp.feed(Reading(running: false, speed: 0), at: t0 + 1500)
let sp = rp.check(at: t0 + 2100)
check(sp?.duration == 1200 && sp?.paused == 300 && sp?.end == t0 + 1500 && sp?.distanceKm == 1.0, "pause/resume: \(String(describing: sp))")
check(sp?.bizevent["paused_s"] as? Int == 300, "paused_s in bizevent")

// disconnect while walking finishes immediately
var rd = Recorder(device: "pad", proto: "ftms")
_ = rd.feed(Reading(running: true, speed: 3), at: t0)
check(rd.finish(at: t0 + 120)?.duration == 120, "disconnect finish")

// counters reset by the device at start → raw value used
var rec2 = Recorder(device: "pad", proto: "kingsmith")
_ = rec2.feed(Reading(running: true, speed: 3, distanceKm: 5), at: t0)
_ = rec2.feed(Reading(running: true, speed: 3, distanceKm: 0.4), at: t0 + 600)
check(rec2.finish(at: t0 + 600)?.distanceKm == 0.4, "counter reset")

// too short → dropped
var rs = Recorder(device: "pad", proto: "ftms")
_ = rs.feed(Reading(running: true, speed: 2), at: t0)
_ = rs.feed(Reading(running: false), at: t0 + 10)
check(rs.feed(Reading(running: false, standby: true), at: t0 + 11) == nil, "short session dropped")

print("all checks passed")
