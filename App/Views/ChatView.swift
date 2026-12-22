import PhotosUI
import SwiftUI

struct ChatView: View {
  @EnvironmentObject var chat: ChatModel
  @State private var draft = ""
  @State private var photoItem: PhotosPickerItem?
  @State private var showSettings = false
  @FocusState private var focused: Bool

  var body: some View {
    NavigationStack {
      Group {
        if !chat.supported {
          Unsupported()
        } else if chat.downloaded[chat.kind] != true {
          DownloadCard(kind: chat.kind)
        } else {
          conversation
        }
      }
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .principal) {
          Picker("Model", selection: $chat.kind) {
            ForEach(ModelKind.allCases) { Text($0.short).tag($0) }
          }
          .pickerStyle(.segmented)
          .frame(width: 180)
          .disabled(chat.busy)
        }
        ToolbarItem(placement: .topBarLeading) {
          Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button { chat.newChat() } label: { Image(systemName: "square.and.pencil") }
            .disabled(chat.busy || chat.messages.isEmpty)
        }
      }
      .sheet(isPresented: $showSettings) { SettingsView().environmentObject(chat) }
      .alert(chat.notice ?? "", isPresented: Binding(get: { chat.notice != nil }, set: { if !$0 { chat.notice = nil } })) {
        Button("OK", role: .cancel) {}
      }
    }
    .onChange(of: chat.kind) { chat.preload() }
    .onAppear { chat.preload() }
  }

  private var conversation: some View {
    VStack(spacing: 0) {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 18) {
            if chat.messages.isEmpty { EmptyChat() }
            ForEach(chat.messages) { m in
              MessageRow(message: m, showSpeed: chat.showSpeed).id(m.id)
            }
            Color.clear.frame(height: 1).id("bottom")
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: chat.messages.last?.text) { proxy.scrollTo("bottom", anchor: .bottom) }
        .onChange(of: chat.messages.last?.thoughts) { proxy.scrollTo("bottom", anchor: .bottom) }
        .onChange(of: chat.messages.count) { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
      }
      if chat.loadingModel {
        Label("Loading \(chat.kind.title)…", systemImage: "cpu").font(.footnote).foregroundStyle(.secondary).padding(6)
      } else if let e = chat.loadError {
        Text(e).font(.footnote).foregroundStyle(.red).padding(6)
      }
      inputBar
    }
  }

  private var inputBar: some View {
    VStack(spacing: 8) {
      if !chat.attachments.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack {
            ForEach(Array(chat.attachments.enumerated()), id: \.offset) { i, a in
              Image(uiImage: a.thumb).resizable().scaledToFill().frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topTrailing) {
                  Button { chat.attachments.remove(at: i) } label: {
                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                      .foregroundStyle(.white, .black.opacity(0.6))
                  }.offset(x: 6, y: -6)
                }
            }
          }.padding(.horizontal, 4).padding(.top, 6)
        }
      }
      HStack(alignment: .bottom, spacing: 10) {
        PhotosPicker(selection: $photoItem, matching: .images) {
          Image(systemName: "photo").font(.system(size: 20)).frame(width: 36, height: 36)
        }
        .disabled(chat.busy)
        .onChange(of: photoItem) {
          guard let item = photoItem else { return }
          Task {
            if chat.downloaded[.vision] != true {
              chat.kind = .vision
            } else if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) {
              chat.attach(img)
            }
            photoItem = nil
          }
        }
        TextField(chat.kind == .vision ? "Ask about a photo, or anything" : "Message", text: $draft, axis: .vertical)
          .lineLimit(1...6)
          .focused($focused)
          .padding(.horizontal, 14).padding(.vertical, 9)
          .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
        if chat.busy {
          Button { chat.stop() } label: {
            Image(systemName: "stop.circle.fill").font(.system(size: 32))
          }
        } else {
          Button {
            chat.send(draft)
            draft = ""
          } label: {
            Image(systemName: "arrow.up.circle.fill").font(.system(size: 32))
          }
          .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chat.attachments.isEmpty)
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(.bar)
  }
}

struct EmptyChat: View {
  @EnvironmentObject var chat: ChatModel
  var body: some View {
    VStack(spacing: 8) {
      Image(systemName: "drop.fill").font(.system(size: 34)).foregroundStyle(.tint)
      Text(chat.kind.title).font(.headline)
      Text("Runs entirely on this iPhone.").font(.subheadline).foregroundStyle(.secondary)
      if !ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) {
        Text("Liquid's engine is made for iOS 27. If replies look garbled, update iOS in Settings.")
          .font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center).padding(.top, 8)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 120)
  }
}

struct MessageRow: View {
  let message: Message
  let showSpeed: Bool
  @State private var showThoughts = false

  var body: some View {
    if message.role == "user" {
      VStack(alignment: .trailing, spacing: 6) {
        if !message.thumbs.isEmpty {
          HStack {
            ForEach(Array(message.thumbs.enumerated()), id: \.offset) { _, t in
              Image(uiImage: t).resizable().scaledToFit().frame(maxWidth: 200, maxHeight: 200)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
          }
        }
        if !message.text.isEmpty {
          Text(message.text)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 18))
            .textSelection(.enabled)
        }
      }
      .frame(maxWidth: .infinity, alignment: .trailing)
    } else {
      VStack(alignment: .leading, spacing: 8) {
        if !message.thoughts.isEmpty || (!message.thinkingDone && message.streaming) {
          Button { withAnimation(.snappy) { showThoughts.toggle() } } label: {
            HStack(spacing: 4) {
              Text(thoughtLabel)
              Image(systemName: "chevron.right").rotationEffect(.degrees(showThoughts ? 90 : 0))
            }
            .font(.footnote).foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          if showThoughts || (!message.thinkingDone && message.streaming) {
            Text(message.thoughts).font(.footnote).foregroundStyle(.secondary)
              .padding(.leading, 10)
              .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
              .lineLimit(showThoughts ? nil : 4)
          }
        }
        if !message.text.isEmpty {
          Text(LocalizedStringKey(message.text)).textSelection(.enabled)
        } else if message.streaming && message.thinkingDone {
          ProgressView().controlSize(.small)
        }
        if let e = message.error {
          Text(e).font(.footnote).foregroundStyle(.red)
        }
        if message.stopped {
          Text("Stopped").font(.caption).foregroundStyle(.secondary)
        } else if showSpeed, let s = message.stats, s.tokens > 1 {
          Text(speedLine(s)).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var thoughtLabel: String {
    if !message.thinkingDone && message.streaming { return "Thinking…" }
    if let t = message.thoughtSeconds { return String(format: "Thought for %.1f s", t) }
    return "Thoughts"
  }

  private func speedLine(_ s: GenerationStats) -> String {
    var parts = [String(format: "%.0f tok/s", s.tokensPerSecond), "\(s.tokens) tokens"]
    if s.perVerify > 0 { parts.append(String(format: "%.1f per pass", s.perVerify)) }
    if s.visionMs > 0 { parts.append(String(format: "photo %.1f s", s.visionMs / 1000)) }
    return parts.joined(separator: " · ")
  }
}

struct DownloadCard: View {
  @EnvironmentObject var chat: ChatModel
  let kind: ModelKind

  var body: some View {
    VStack(spacing: 16) {
      Spacer()
      Image(systemName: kind == .text ? "text.bubble" : "photo.on.rectangle.angled")
        .font(.system(size: 40)).foregroundStyle(.tint)
      Text(kind.title).font(.title2.weight(.semibold))
      Text("\(kind.blurb) · \(ByteCountFormatter.string(fromByteCount: ModelFiles.totalBytes(kind), countStyle: .file))")
        .foregroundStyle(.secondary)
      if let p = chat.downloadProgress[kind] {
        ProgressView(value: p).frame(maxWidth: 260)
        Text("\(Int(p * 100))% · keep Liquid open").font(.footnote).foregroundStyle(.secondary)
        Button("Cancel", role: .cancel) { chat.cancelDownload(kind) }
      } else {
        Button { chat.download(kind) } label: {
          Text("Download").frame(minWidth: 160)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(Manifest.bundled == nil)
        if let e = chat.downloadError[kind] {
          Text(e).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
        }
      }
      Spacer()
      Text("Liquid AI's model. Downloaded once, then runs offline on this iPhone.")
        .font(.footnote).foregroundStyle(.tertiary).multilineTextAlignment(.center).padding(.horizontal, 32)
    }
    .padding()
  }
}

struct Unsupported: View {
  var body: some View {
    ContentUnavailableView("Needs iPhone 17 or newer", systemImage: "iphone.slash",
                           description: Text("Liquid's engine uses the Neural Accelerators in the A19 chip."))
  }
}

struct SettingsView: View {
  @EnvironmentObject var chat: ChatModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Toggle("Think before answering", isOn: $chat.thinking)
          Toggle("Show speed", isOn: $chat.showSpeed)
        } footer: {
          Text("Thinking gives better answers to harder questions but takes longer.")
        }
        Section("Downloaded models") {
          ForEach(ModelKind.allCases) { k in
            HStack {
              VStack(alignment: .leading) {
                Text(k.title)
                Text(ByteCountFormatter.string(fromByteCount: ModelFiles.totalBytes(k), countStyle: .file))
                  .font(.caption).foregroundStyle(.secondary)
              }
              Spacer()
              if chat.downloaded[k] == true {
                Button("Delete", role: .destructive) { Task { await chat.deleteModel(k) } }
                  .disabled(chat.busy)
              } else {
                Text("Not downloaded").foregroundStyle(.secondary)
              }
            }
          }
        }
        Section {
          LabeledContent("Engine", value: "Liquid lfm3-metal")
          LabeledContent("Speed-up", value: ModelFiles.wanted(chat.kind).contains { $0.local == "draft.bin" } ? "DFlash2 drafter" : "None")
        }
      }
      .navigationTitle("Settings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
  }
}
