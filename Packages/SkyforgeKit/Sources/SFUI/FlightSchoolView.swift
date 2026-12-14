// SKYFORGE — Apache-2.0
// Flight school menu: the course in order, with what is locked, open and passed. Tapping an open lesson flies it.
#if canImport(SwiftUI) && canImport(MetalKit)
import SwiftUI
import SFGameplay

struct FlightSchoolView: View {
    let onStart: (FlightLesson) -> Void
    @State private var progress = FlightSchoolStore(url: FlightSchoolStore.defaultURL).load()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(FlightSchoolCurriculum.lessons) { lesson in
                    lessonRow(lesson)
                }
            } header: {
                Text("Course")
            } footer: {
                Text("Lessons unlock in order. The instructor's debrief appears under the HUD after each landing.")
            }
            Section {
                ForEach(Licence.allCases, id: \.self) { licence in
                    LabeledContent(licence.displayName) {
                        Text(progress.holds(licence) ? "Held" : "Not yet")
                    }
                }
            } header: {
                Text("Licences")
            }
        }
        .navigationTitle("Flight school")
        .onAppear { progress = FlightSchoolStore(url: FlightSchoolStore.defaultURL).load() }
    }

    private func lessonRow(_ lesson: FlightLesson) -> some View {
        let open = progress.isUnlocked(lesson)
        return Button {
            onStart(lesson)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(lesson.title).font(.headline)
                Text(status(for: lesson)).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(!open)
        .accessibilityHint(open ? "Starts this lesson" : "Locked until the lesson before it is passed")
    }

    private func status(for lesson: FlightLesson) -> String {
        if progress.isCompleted(lesson) {
            return lesson.kind == .checkride ? "Passed" : "Completed"
        }
        guard progress.isUnlocked(lesson) else { return "Locked. Pass the lesson before it first." }
        if lesson.kind == .checkride {
            let attempts = progress.checkrideAttempts[lesson.id] ?? 0
            return attempts == 0 ? "Checkride. Stricter standards." : "Checkride. Attempts so far: \(attempts)."
        }
        return lesson.instructorBriefing.first ?? "Ready to fly"
    }
}
#endif
