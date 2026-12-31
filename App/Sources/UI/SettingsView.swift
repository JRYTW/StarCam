import SwiftUI

struct SettingsView: View {
  @EnvironmentObject private var model: AppModel
  @ObservedObject var director: CaptureDirector
  @Environment(\.dismiss) private var dismiss
  @State private var darks = DarkLibrary.names
  @State private var asksForDarks = false

  var body: some View {
    NavigationStack {
      Form {
        Section("拍攝") {
          Toggle("語音提示", isOn: $model.settings.speaks)
          Toggle("自動存到「照片」", isOn: $model.settings.savesToPhotos)
          Toggle(isOn: $model.settings.keepsRAW) { VStack(alignment: .leading) { Text("保留每張 DNG"); Text("每張約 12–25 MB，10 分鐘會超過 6 GB").font(.footnote).foregroundStyle(Theme.quiet) } }
          LabeledContent("星空白平衡") { Stepper("\(Int(model.settings.kelvin))K", value: $model.settings.kelvin, in: 2500...8000, step: 100) }
        }
        Section {
          Toggle("自動套用暗場", isOn: $model.settings.usesDark)
          Button("拍攝暗場…") { asksForDarks = true }
          if !darks.isEmpty { Button("清除 \(darks.count) 組暗場", role: .destructive) { DarkLibrary.clear(); darks = DarkLibrary.names } }
        } header: { Text("暗場校正") } footer: { Text("蓋住鏡頭拍一組，可以扣掉感光元件固定的雜訊。不拍也能用：熱點會自動偵測。") }
        Section("畫面") { Toggle("紅光模式", isOn: $model.settings.redLight) }
        Section { LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") }
      }
      .navigationTitle("設定").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
      .confirmationDialog("用手指或布完全蓋住鏡頭。每顆鏡頭約 1 分鐘。", isPresented: $asksForDarks, titleVisibility: .visible) {
        ForEach(CameraController.available) { k in Button(k.name) { dismiss(); director.takeDarks(k) } }
      }
    }
  }
}
