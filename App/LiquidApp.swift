import SwiftUI

@main
struct LiquidApp: App {
  @StateObject private var chat = ChatModel()

  var body: some Scene {
    WindowGroup {
      ChatView().environmentObject(chat)
    }
  }
}
