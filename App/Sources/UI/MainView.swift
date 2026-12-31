import StarCore
import SwiftUI

struct MainView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var motion: MotionMonitor
  @EnvironmentObject private var places: PlaceFinder
  @ObservedObject var director: CaptureDirector
  @Environment(\.scenePhase) private var scene
  @State private var sheet: Sheet?
  @State private var opened: Shot?

  enum Sheet: String, Identifiable {
    case gallery, settings, plan
    var id: String { rawValue }
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Group {
        if director.phase.isBusy {
          CaptureView(director: director)
        } else if model.settings.mode == .wholeSky {
          WholeSkyView()
        } else {
          CameraView(director: director)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      if !director.phase.isBusy { modes }
      footer
    }
    .background(Color.black)
    .overlay {
      // While the phone lies on its face, the display must not light up the grass.
      if director.phase.isBusy, motion.isFaceDown { Color.black.ignoresSafeArea() }
    }
    .onAppear {
      motion.start()
      places.start()
    }
    .task(id: model.settings.mode) { if model.settings.mode != .wholeSky { await model.look() } else if !director.phase.isBusy { director.camera.stop() } }
    .onChange(of: scene) { _, new in
      if new == .active {
        motion.start()
        if model.settings.mode != .wholeSky { Task { await model.look() } }
      } else if new == .background, !director.phase.isBusy {
        director.camera.stop()
      }
    }
    // Lying the phone down is all that is needed.
    .onChange(of: motion.isFaceDown && motion.isStill) { _, ready in
      if ready, scene == .active, sheet == nil, opened == nil, model.settings.mode == .wholeSky, model.settings.startsWhenFlat, !director.phase.isBusy { director.start(model.settings) }
    }
    .onChange(of: director.phase) { _, new in
      if case .done(let id) = new {
        model.reload()
        opened = model.shots.first { $0.id == id }
        director.reset()
      } else if case .failed(let why) = new {
        model.problem = why
        director.reset()
      } else if new == .idle, opened == nil, model.settings.mode != .wholeSky {
        Task { await model.look() }
      }
    }
    .sheet(item: $sheet) { s in
      Group {
        switch s {
        case .gallery: GalleryView()
        case .settings: SettingsView(director: director)
        case .plan: PlanView()
        }
      }.modifier(RedLight(isOn: model.settings.redLight))
    }
    .fullScreenCover(item: $opened, onDismiss: { if model.settings.mode != .wholeSky { Task { await model.look() } } }) { EditorView(shot: $0, note: director.lastProblem).modifier(RedLight(isOn: model.settings.redLight)) }
    .alert("無法完成", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
      Button("好", role: .cancel) {}
    } message: { Text(model.problem ?? "") }
    .background(ShutterKeys { press() })
  }

  private func press() { director.phase.isBusy ? director.finishNow() : director.start(model.settings) }

  private var header: some View {
    HStack {
      Button { model.settings.redLight.toggle() } label: { Image(systemName: model.settings.redLight ? "moon.circle.fill" : "moon.circle") }
        .accessibilityLabel("紅光模式")
      Spacer()
      if !director.phase.isBusy {
        Button { sheet = .plan } label: { Label("今晚的天空", systemImage: "sparkles").font(.subheadline.weight(.medium)) }
        Spacer()
      }
      Button { sheet = .settings } label: { Image(systemName: "slider.horizontal.3") }
        .accessibilityLabel("設定").opacity(director.phase.isBusy ? 0 : 1).disabled(director.phase.isBusy)
    }
    .font(.title3)
    .padding(.horizontal, 20)
    .frame(height: 48)
  }

  private var modes: some View {
    ScrollViewReader { reader in
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 22) {
          ForEach(CaptureMode.allCases) { m in
            Button { model.settings.mode = m } label: {
              Text(m.name).font(.subheadline.weight(m == model.settings.mode ? .bold : .regular)).foregroundStyle(m == model.settings.mode ? Theme.accent : .white.opacity(0.75))
                .frame(minHeight: 44)
            }.id(m)
          }
        }.padding(.horizontal, 24)
      }
      .onAppear { reader.scrollTo(model.settings.mode, anchor: .center) }
      .onChange(of: model.settings.mode) { _, m in withAnimation { reader.scrollTo(m, anchor: .center) } }
    }
  }

  private var footer: some View {
    HStack {
      Button { sheet = .gallery } label: {
        Group {
          if let s = model.shots.first, let i = UIImage(contentsOfFile: ShotStore.shared.thumbnail(s.id).path) {
            Image(uiImage: i).resizable().scaledToFill()
          } else {
            Theme.panel.overlay(Image(systemName: "photo.on.rectangle").foregroundStyle(Theme.quiet))
          }
        }
        .frame(width: 52, height: 52).clipShape(RoundedRectangle(cornerRadius: 10))
      }
      .accessibilityLabel("作品").opacity(director.phase.isBusy ? 0 : 1).disabled(director.phase.isBusy)
      Spacer()
      ShutterButton(isBusy: director.phase.isBusy) { press() }
      Spacer()
      Button("取消") { director.cancel() }.frame(width: 52, height: 52).opacity(director.phase.isBusy ? 1 : 0).disabled(!director.phase.isBusy)
    }
    .padding(.horizontal, 28)
    .padding(.vertical, 12)
  }
}
