// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: CaptureController?
    private var quitting = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let c = controller, !quitting else { return .terminateNow }
        if c.recState == .recording {
            let a = NSAlert()
            a.messageText = "Stop recording and quit?"
            a.informativeText = "The recording so far will be saved."
            a.addButton(withTitle: "Stop and Quit")
            a.addButton(withTitle: "Keep Recording")
            if a.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        quitting = true
        c.shutdown { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@main
struct GVCaptureApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = CaptureController()

    var body: some Scene {
        WindowGroup("GV Capture") {
            ContentView()
                .environmentObject(controller)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear { appDelegate.controller = controller }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Capture") {
                Button(controller.recState == .recording ? "Stop Recording" : "Start Recording") {
                    controller.toggleRecording()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!(controller.canRecord || controller.recState == .recording))

                Divider()

                Button("Show Last Recording in Finder") { controller.revealLastRecording() }
                    .disabled(controller.lastRecording == nil)
                Button("Open Recordings Folder") { controller.openFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }
    }
}
