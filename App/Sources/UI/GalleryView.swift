import SwiftUI

struct GalleryView: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @State private var opened: Shot?
  @State private var doomed: Shot?

  var body: some View {
    NavigationStack {
      Group {
        if model.shots.isEmpty {
          Message(icon: "sparkles", text: "還沒有作品。\n把手機螢幕朝下平放，拍下第一片星空。")
        } else {
          ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 16) {
              ForEach(model.shots) { s in
                Button { opened = s } label: { tile(s) }.buttonStyle(.plain).accessibilityIdentifier("shot")
                  .contextMenu { Button("刪除", systemImage: "trash", role: .destructive) { doomed = s } }
              }
            }.padding(16)
          }
        }
      }
      .navigationTitle("作品").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
      .fullScreenCover(item: $opened) { EditorView(shot: $0, note: nil).modifier(RedLight(isOn: model.settings.redLight)) }
      .confirmationDialog("刪除這張作品？原始疊合資料也會一起刪除，無法復原。", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), titleVisibility: .visible) {
        Button("刪除", role: .destructive) { if let d = doomed { model.delete(d) } }
      }
    }
  }

  private func tile(_ s: Shot) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Color.clear.aspectRatio(1, contentMode: .fit).overlay {
        if let i = UIImage(contentsOfFile: ShotStore.shared.thumbnail(s.id).path) { Image(uiImage: i).resizable().scaledToFill() } else { Theme.panel }
      }.clipShape(RoundedRectangle(cornerRadius: 10))
      Text(s.mode.name).font(.subheadline.weight(.medium))
      Text("\(s.date.formatted(date: .numeric, time: .shortened)) · \(s.frames) 張").font(.caption).foregroundStyle(Theme.quiet)
    }
  }
}
