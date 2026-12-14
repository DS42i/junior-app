import AppIntents

/// Run from the CarPlay automation ("ג'וניור נהיגה") — works with the phone locked
/// (openAppWhenRun = false): wakes the app process and arms the OBD connection.
struct StartDriveIntent: AppIntent {
  static let title: LocalizedStringResource = "התחל נסיעה – ג'וניור רכב"
  static let description = IntentDescription("מחבר את ג'וניור רכב למתאם ה-OBD ומתחיל ניטור מנוע.")
  static let openAppWhenRun: Bool = false

  func perform() async throws -> some IntentResult {
    JuniorCarCore.shared.boot()
    JuniorCarCore.shared.arm(reason: "intent")
    // keep the process alive a few seconds so the BLE connect / first probe can start
    try? await Task.sleep(nanoseconds: 8_000_000_000)
    return .result()
  }
}

struct JuniorCarShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: StartDriveIntent(),
      phrases: ["Start drive in \(.applicationName)"],
      shortTitle: "התחל נסיעה",
      systemImageName: "car.fill"
    )
  }
}
