import AppKit
import SwiftUI

/// 库文件夹管理：在不离开印前台的情况下整理客户文件夹，并查看每个客户下的工单。
/// 工单本身仍然通过工单页面维护；这里只管理真实的目录结构。
struct LibraryManagerView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var customers: [String] = []
    @State private var selectedCustomer: String?
    @State private var newCustomerName = ""
    @State private var renameTarget: String?
    @State private var renameText = ""
    @State private var deleteTarget: String?
    @State private var errorMessage: String?

    private var jobsInSelection: [Job] {
        guard let selectedCustomer else { return [] }
        return store.jobs
            .filter { $0.customer == selectedCustomer || $0.relativePath.hasPrefix(selectedCustomer + "/") }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                customerColumn
                Divider()
                detailColumn
            }
            Divider()
            footer
        }
        .frame(minWidth: 720, minHeight: 470)
        .onAppear {
            reloadCustomers()
            if selectedCustomer == nil { selectedCustomer = customers.first }
        }
        .alert("重命名客户文件夹", isPresented: renamePresented) {
            TextField("新的文件夹名称", text: $renameText)
            Button("保存") { commitRename() }
            Button("取消", role: .cancel) { renameTarget = nil }
        } message: {
            Text("文件夹里的工单会一起更新客户名。")
        }
        .alert("删除空文件夹？", isPresented: deletePresented) {
            Button("移到废纸篓", role: .destructive) { commitDelete() }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("只会删除空文件夹。文件夹会进入 macOS 废纸篓，可在访达中恢复。")
        }
        .alert("无法完成操作", isPresented: errorPresented) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "folder.badge.gearshape")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text("库文件夹管理")
                    .font(.title3.weight(.semibold))
                Text(store.libraryURL?.path ?? "还没有选择库文件夹")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button("在访达中打开") {
                if let url = store.libraryURL { NSWorkspace.shared.open(url) }
            }
            .disabled(store.libraryURL == nil)
            Button("重新扫描") {
                store.reload()
                reloadCustomers()
            }
            Button("完成") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(14)
    }

    private var customerColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("客户文件夹")
                    .font(.headline)
                Spacer()
                Text("\(customers.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            List(selection: $selectedCustomer) {
                ForEach(customers, id: \.self) { name in
                    HStack(spacing: 7) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.secondary)
                        Text(name)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        let count = store.jobs.filter { $0.customer == name || $0.relativePath.hasPrefix(name + "/") }.count
                        Text(count == 0 ? "空" : "\(count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .tag(name)
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if customers.isEmpty {
                    Text("还没有客户文件夹")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                TextField("新客户文件夹名称", text: $newCustomerName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { createCustomer() }
                Button("新建") { createCustomer() }
                    .disabled(newCustomerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(10)
        }
        .frame(width: 250)
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let selectedCustomer {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedCustomer)
                            .font(.title2.weight(.semibold))
                            .lineLimit(1)
                        Text("\(jobsInSelection.count) 张工单")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重命名…") {
                        renameTarget = selectedCustomer
                        renameText = selectedCustomer
                    }
                    .disabled(selectedCustomer.isEmpty)
                    Button("在访达中显示") {
                        revealCustomer(selectedCustomer)
                    }
                    Button("移到废纸篓", role: .destructive) {
                        deleteTarget = selectedCustomer
                    }
                    .disabled(!jobsInSelection.isEmpty)
                    .help(jobsInSelection.isEmpty ? "删除空文件夹" : "文件夹里还有工单，请先处理工单")
                }
                .padding(14)
                Divider()

                if jobsInSelection.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "folder")
                            .font(.system(size: 30))
                            .foregroundStyle(.tertiary)
                        Text("这个客户文件夹还是空的")
                            .font(.headline)
                        Text("新建工单时把客户填为「\(selectedCustomer)」，它就会出现在这里。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("在访达中显示") { revealCustomer(selectedCustomer) }
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(jobsInSelection) { job in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(job.shortLabel)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                Text(job.relativePath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            if job.isRush {
                                Text("加急")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.red)
                            }
                            if job.completedAt != nil {
                                Label("已完成", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else if !job.gaps.isEmpty {
                                Text(job.gapSummary)
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                            }
                            Button("打开") {
                                store.selectedJobID = job.id
                                dismiss()
                            }
                            .controlSize(.small)
                            Button {
                                if let folder = store.libraryURL?
                                    .appendingPathComponent(job.relativePath, isDirectory: true) {
                                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                                }
                            } label: {
                                Image(systemName: "folder")
                            }
                            .buttonStyle(.borderless)
                            .help("在访达中显示这张工单的文件夹")
                        }
                        .padding(.vertical, 4)
                    }
                    .listStyle(.inset)
                }
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 30))
                    .foregroundStyle(.tertiary)
                Text("从左边选择或新建一个客户文件夹")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text("这里管理库根目录下的客户文件夹：可新建、重命名、删除空文件夹。工单内的「来稿 / 工单 / 刀线 / 工艺 / 输出」文件夹可直接在文件列表里右键新建、重命名或移除，空文件夹也可以。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })
    }

    private var errorPresented: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private func reloadCustomers() {
        customers = store.libraryCustomerFolders()
        if let selectedCustomer, !customers.contains(selectedCustomer) {
            self.selectedCustomer = customers.first
        }
    }

    private func createCustomer() {
        do {
            let name = try store.createLibraryCustomerFolder(named: newCustomerName)
            newCustomerName = ""
            reloadCustomers()
            selectedCustomer = name
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func commitRename() {
        guard let old = renameTarget else { return }
        do {
            let newName = try store.renameLibraryCustomerFolder(from: old, to: renameText)
            renameTarget = nil
            reloadCustomers()
            selectedCustomer = customers.contains(newName) ? newName : customers.first
        } catch {
            renameTarget = nil
            errorMessage = error.localizedDescription
        }
    }

    private func commitDelete() {
        guard let target = deleteTarget else { return }
        do {
            try store.deleteLibraryCustomerFolder(target)
            deleteTarget = nil
            selectedCustomer = nil
            reloadCustomers()
        } catch {
            deleteTarget = nil
            errorMessage = error.localizedDescription
        }
    }

    private func revealCustomer(_ name: String) {
        guard let url = store.libraryURL?.appendingPathComponent(name, isDirectory: true) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
