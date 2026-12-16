import KeyHolder
import Magnet
import SwiftUI

struct ShortcutRecorder: NSViewRepresentable {
    let keyCombo: KeyCombo?
    let clearButtonMode: RecordView.ClearButtonMode
    private let canRecord: (KeyCombo) -> Bool
    private let attemptChange: (KeyCombo?) -> Bool

    init(
        keyCombo: KeyCombo?,
        clearButtonMode: RecordView.ClearButtonMode = .whenRecorded,
        canRecord: @escaping (KeyCombo) -> Bool,
        didChange: @escaping (KeyCombo?) -> Void
    ) {
        self.keyCombo = keyCombo
        self.clearButtonMode = clearButtonMode
        self.canRecord = canRecord
        self.attemptChange = {
            didChange($0)
            return true
        }
    }

    init(keyCombo: KeyCombo?, attemptChange: @escaping (KeyCombo?) -> Bool) {
        self.keyCombo = keyCombo
        self.clearButtonMode = .whenRecorded
        self.canRecord = { _ in true }
        self.attemptChange = attemptChange
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(keyCombo: keyCombo, canRecord: canRecord, attemptChange: attemptChange)
    }

    func makeNSView(context: Context) -> RecordView {
        let view = RecordView()
        view.delegate = context.coordinator
        view.keyCombo = keyCombo
        view.tintColor = .controlAccentColor
        view.borderColor = .separatorColor
        view.borderWidth = 1
        view.cornerRadius = 8
        view.clearButtonMode = clearButtonMode
        return view
    }

    func updateNSView(_ nsView: RecordView, context: Context) {
        context.coordinator.keyCombo = keyCombo
        context.coordinator.canRecord = canRecord
        context.coordinator.attemptChange = attemptChange
        nsView.clearButtonMode = clearButtonMode
        if !nsView.isRecording, nsView.keyCombo != keyCombo {
            nsView.keyCombo = keyCombo
        }
    }

    static func dismantleNSView(_ nsView: RecordView, coordinator: Coordinator) {
        nsView.endRecording()
        nsView.delegate = nil
    }

    final class Coordinator: NSObject, RecordViewDelegate {
        var keyCombo: KeyCombo?
        var canRecord: (KeyCombo) -> Bool
        var attemptChange: (KeyCombo?) -> Bool

        init(
            keyCombo: KeyCombo?,
            canRecord: @escaping (KeyCombo) -> Bool,
            attemptChange: @escaping (KeyCombo?) -> Bool
        ) {
            self.keyCombo = keyCombo
            self.canRecord = canRecord
            self.attemptChange = attemptChange
        }

        func recordViewShouldBeginRecording(_ recordView: RecordView) -> Bool { true }

        func recordView(_ recordView: RecordView, canRecordKeyCombo keyCombo: KeyCombo) -> Bool {
            canRecord(keyCombo)
        }

        func recordView(_ recordView: RecordView, didChangeKeyCombo keyCombo: KeyCombo?) {
            if attemptChange(keyCombo) {
                self.keyCombo = keyCombo
            } else {
                recordView.keyCombo = self.keyCombo
                NSSound.beep()
            }
        }

        func recordViewDidEndRecording(_ recordView: RecordView) {}
    }
}
