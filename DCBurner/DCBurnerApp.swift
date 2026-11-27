//
//  DCBurnerApp.swift
//  DCBurner
//

import SwiftUI

@main
struct DCBurnerApp: App {
    @StateObject private var model = BurnModel()

    var body: some Scene {
        WindowGroup("DC Burner") {
            ContentView().environmentObject(model)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) { }
        }
    }
}
