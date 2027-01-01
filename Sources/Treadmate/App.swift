import AppKit
import PadCore
import SwiftUI

@main
struct TreadmateApp: App {
  private let pad = Pad()  // App is created once; no @State needed (and its macro needs full Xcode)
  private let outbox = Outbox()

  var body: some Scene {
    Window("Treadmate", id: "main") {
      ContentView(pad: pad, outbox: outbox)
        .task {
          pad.onSession = { outbox.add($0) }
          await outbox.flush()  // retry anything left from earlier runs
        }
    }
    .windowResizability(.contentSize)
    MenuBarExtra {
      MenuBarMenu(pad: pad, outbox: outbox)
    } label: {
      MenuBarLabel(pad: pad)
    }
    Settings { SettingsView(outbox: outbox) }
  }
}

struct ContentView: View {
  let pad: Pad
  let outbox: Outbox
  @AppStorage("speedStep") private var step = 0.1
  @AppStorage("pauseMinutes") private var pauseMinutes = 10.0
  @AppStorage("showAllDevices") private var showAll = false

  var body: some View {
    VStack(spacing: 16) {
      switch pad.state {
      case .off:
        ContentUnavailableView("Bluetooth is off or not allowed", systemImage: "antenna.radiowaves.left.and.right.slash")
      case .scanning:
        picker
      case .connecting:
        ProgressView("Connecting to \(pad.name)… turn the pad on")
        Button("Pick another device") { pad.forget() }
      case .unsupported:
        ContentUnavailableView(
          "\(pad.name) has no KingSmith or FTMS service", systemImage: "questionmark.circle")
        Button("Pick another device") { pad.forget() }
      case .connected:
        controls
      }
      Divider()
      footer
    }
    .padding()
    .frame(width: 340)
  }

  private var picker: some View {
    VStack(alignment: .leading) {
      HStack {
        Text("Pick your pad").font(.headline)
        Spacer()
        Toggle("Show all devices", isOn: $showAll).toggleStyle(.checkbox).font(.caption)
      }
      List(pad.found.filter { showAll || pad.likelyPads.contains($0.identifier) }, id: \.identifier) { p in
        Button(p.name ?? "?") { pad.connect(p) }.buttonStyle(.link)
      }
      .frame(height: 220)
    }
  }

  private var controls: some View {
    VStack(spacing: 12) {
      Text(pad.name).font(.headline)
      VStack(spacing: 0) {
        Text((pad.live.speed ?? 0).formatted(.number.precision(.fractionLength(1))))
          .font(.system(size: 64, weight: .semibold, design: .rounded))
          .monospacedDigit()
        Text("km/h").foregroundStyle(.secondary)
      }
      HStack {
        Button { pad.change(by: -step) } label: { Image(systemName: "minus").frame(width: 24, height: 24) }
          .keyboardShortcut(.downArrow, modifiers: [])
        Text("target \(pad.target, specifier: "%.1f")").monospacedDigit().frame(width: 90)
        Button { pad.change(by: step) } label: { Image(systemName: "plus").frame(width: 24, height: 24) }
          .keyboardShortcut(.upArrow, modifiers: [])
      }
      Group {
        if pad.live.running == true {
          Button("Stop") { pad.stop() }.tint(.red)
        } else {
          Button(pad.paused ? "Resume" : "Start") { pad.start(speed: pad.target) }.tint(.green)
          if pad.paused {
            Button("End session") { pad.endSession() }
          }
        }
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .keyboardShortcut(.space, modifiers: [])

      Grid(alignment: .leading, verticalSpacing: 4) {
        if let since = pad.recordingSince {
          GridRow {
            Text("Time")
            if let e = pad.live.elapsed {
              Text(Duration.seconds(e).formatted(.time(pattern: .hourMinuteSecond))).monospacedDigit()
            } else {
              Text(since, style: .timer).monospacedDigit()
            }
          }
        }
        if pad.paused {
          GridRow { Text("Paused"); Text("ends after \(Int(pauseMinutes)) min or standby") }
        }
        if let d = pad.live.distanceKm { GridRow { Text("Distance"); Text("\(d, specifier: "%.2f") km") } }
        if let s = pad.live.steps { GridRow { Text("Steps"); Text("\(s)") } }
        if let k = pad.live.kcal { GridRow { Text("Energy"); Text("\(k) kcal") } }
        if let h = pad.live.heartRate { GridRow { Text("Heart rate"); Text("\(h) bpm") } }
      }
      .foregroundStyle(.secondary)
      Button("Forget this pad") { pad.forget() }.buttonStyle(.link).font(.caption)
    }
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 4) {
      if let s = outbox.last {
        Text(
          "Last: \(Int(s.duration / 60)) min, \((s.distanceKm ?? 0).formatted(.number.precision(.fractionLength(2)))) km"
        )
      }
      if !outbox.status.isEmpty { Text(outbox.status).foregroundStyle(.secondary) }
      ForEach(outbox.pending) { p in
        HStack {
          Text(
            "\(p.session.start.formatted(date: .omitted, time: .shortened)) · \(Int(p.session.duration / 60)) min · \((p.session.distanceKm ?? 0).formatted(.number.precision(.fractionLength(2)))) km"
          )
          Spacer()
          Button("Discard", role: .destructive) { outbox.discard(p) }
        }
      }
      if !outbox.pending.isEmpty {
        HStack {
          Text("Sent automatically 2 min after the session ends").foregroundStyle(.secondary)
          Spacer()
          Button("Send now") { Task { await outbox.flush(force: true) } }
        }
      }
    }
    .font(.caption)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

}

struct MenuBarLabel: View {
  let pad: Pad

  var body: some View {
    if pad.live.running == true, let v = pad.live.speed {
      Text("\(v, specifier: "%.1f") km/h")
    } else {
      Image(systemName: "figure.walk")
    }
  }
}

struct MenuBarMenu: View {
  let pad: Pad
  let outbox: Outbox
  @AppStorage("speedStep") private var step = 0.1
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    if pad.state == .connected {
      if pad.live.running == true {
        Text("\(pad.name) · target \(pad.target, specifier: "%.1f") km/h")
        Button("Faster") { pad.change(by: step) }
        Button("Slower") { pad.change(by: -step) }
        Button("Stop") { pad.stop() }
      } else {
        Text(pad.name)
        Button(pad.paused ? "Resume" : "Start") { pad.start(speed: pad.target) }
        if pad.paused {
          Button("End session") { pad.endSession() }
        }
      }
    } else {
      Text("Not connected")
    }
    if let p = outbox.pending.last {
      Divider()
      Text("Ended \(p.session.end.formatted(date: .omitted, time: .shortened)) · \(Int(p.session.duration / 60)) min · \((p.session.distanceKm ?? 0).formatted(.number.precision(.fractionLength(2)))) km")
      Button("Send now") { Task { await outbox.flush(force: true) } }
      Button("Discard") { outbox.discard(p) }
    }
    Divider()
    Button("Open Treadmate") {
      openWindow(id: "main")
      NSApp.activate()
    }
    SettingsLink()
    Divider()
    Button("Quit Treadmate") { NSApp.terminate(nil) }
  }
}

struct SettingsView: View {
  @Bindable var outbox: Outbox
  @AppStorage("tenant") private var tenant = ""
  @AppStorage("maxSpeed") private var maxSpeed = 6.0
  @AppStorage("speedStep") private var step = 0.1
  @AppStorage("pauseMinutes") private var pauseMinutes = 10.0

  var body: some View {
    Form {
      Section("Dynatrace") {
        TextField("Tenant URL", text: $tenant, prompt: Text("https://abc12345.live.dynatrace.com"))
        SecureField("API token", text: $outbox.tokenDraft, prompt: Text("platform token, scope openpipeline:bizevents:ingest"))
        HStack {
          Button("Save") { outbox.saveToken() }
          Text(outbox.status).foregroundStyle(.secondary)
        }
      }
      Section("Pad") {
        Stepper("Max speed: \(maxSpeed, specifier: "%.1f") km/h", value: $maxSpeed, in: 1...12, step: 0.5)
        Stepper("Speed step: \(step, specifier: "%.1f") km/h", value: $step, in: 0.1...1, step: 0.1)
        Stepper("Pause ends session after \(Int(pauseMinutes)) min", value: $pauseMinutes, in: 1...60)
      }
    }
    .formStyle(.grouped)
    .frame(width: 460)
  }
}
