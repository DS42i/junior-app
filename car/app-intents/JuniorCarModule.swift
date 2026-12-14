internal import ExpoModulesCore

/// JS bridge for the setup/status screen. The core runs without JS (background wakes).
final class JuniorCarModule: Module {
  public func definition() -> ExpoModulesCore.ModuleDefinition {
    Name("JuniorCar")
    Events("onStatus", "onDevice", "onLog")

    OnCreate {
      JuniorCarCore.shared.listener = { [weak self] name, body in
        self?.sendEvent(name, body)
      }
      JuniorCarCore.shared.boot()
    }

    Function("status") { () -> [String: Any] in JuniorCarCore.shared.statusDict() }
    Function("log") { () -> [String] in JuniorCarCore.shared.logLines() }
    Function("startScan") { JuniorCarCore.shared.startScan() }
    Function("stopScan") { JuniorCarCore.shared.stopScan() }
    Function("choose") { (id: String) in JuniorCarCore.shared.choose(id) }
    Function("forget") { JuniorCarCore.shared.forget() }
    Function("arm") { JuniorCarCore.shared.arm(reason: "manual") }
    Function("setConfig") { (json: String) in JuniorCarCore.shared.setConfig(json) }
    Function("testAlert") { (kind: String) in JuniorCarCore.shared.testAlert(kind) }

    AsyncFunction("pair") { (code: String, promise: Promise) in
      JuniorCarCore.shared.pair(code: code) { ok, err in
        promise.resolve(["ok": ok, "error": err])
      }
    }
  }
}
