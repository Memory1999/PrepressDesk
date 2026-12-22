import SwiftUI

/// A standalone window showing one job, so several jobs can be open side by side.
struct JobWindowView: View {
    let jobID: UUID
    @EnvironmentObject private var store: LibraryStore
    @StateObject private var importSession = ImportSession()

    var body: some View {
        Group {
            if store.jobs.contains(where: { $0.id == jobID }) {
                JobMapView(jobID: jobID, importSession: importSession)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("这张工单已经不在库里")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: $importSession.isPresented, onDismiss: {
            importSession.releaseDroppedCopies()
        }) {
            ImportReviewSheet(session: importSession)
                .environmentObject(store)
        }
    }
}
