import SwiftUI

@main
struct StarCamApp: App {
  @StateObject private var model = AppModel()

  var body: some Scene {
    WindowGroup {
      Group {
        if let director = model.director { MainView(director: director) } else { Message(icon: "exclamationmark.triangle", text: "這台裝置無法使用圖形處理器。") }
      }
      .environmentObject(model)
      .environmentObject(model.motion)
      .environmentObject(model.places)
      .preferredColorScheme(.dark)
      .tint(Theme.accent)
      .modifier(RedLight(isOn: model.settings.redLight))
      .background(Color.black.ignoresSafeArea())
      .statusBarHidden()
    }
  }
}
