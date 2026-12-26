import SwiftUI

struct TranslationModelsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    @State private var showsCatalog = false

    var body: some View {
        Section {
            HStack {
                Button {
                    showsCatalog = true
                } label: {
                    Label("添加模型", systemImage: "plus")
                }
                .disabled(viewModel.currentAccount == nil || viewModel.isTestingTranslation)
                .popover(isPresented: $showsCatalog) {
                    ModelCatalog(viewModel: viewModel)
                }
                Spacer()
                Button("逐个测试 (\(viewModel.models.ids.count))") { viewModel.testAllModels() }
                    .disabled(viewModel.models.ids.isEmpty || viewModel.isTestingTranslation)
            }
            .buttonStyle(.bordered)
            ForEach(viewModel.models.ids, id: \.self) { id in
                modelRow(id)
            }
        } header: {
            Text("翻译模型")
        } footer: {
            Text("点击模型名称设为默认，保存后用于截图翻译。测试只发送示例文字，每个模型请求一次，可能产生费用。")
        }
    }

    private func modelRow(_ id: String) -> some View {
        let selected = viewModel.models.selected == id
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Button {
                    viewModel.selectModel(id)
                } label: {
                    HStack {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        Text(id).lineLimit(1).truncationMode(.middle)
                        if selected {
                            Text("默认").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("设为默认翻译模型")
                .help(selected ? "默认模型 · \(id)" : "设为默认模型 · \(id)")
                Spacer(minLength: 4)
                if viewModel.testingModel == id {
                    ProgressView().controlSize(.small)
                } else {
                    Button("测试") { viewModel.testModel(id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button("移除") { viewModel.removeModel(id) }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .accessibilityLabel("移除 \(id)")
            }
            .disabled(viewModel.isTestingTranslation)
            if let result = viewModel.modelResults[id] {
                Label {
                    Text(result.message).lineLimit(3).textSelection(.enabled)
                } icon: {
                    Image(systemName: result.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(result.isError ? Color.red : Color.green)
                }
                .font(.caption)
                .help(result.message)
            }
        }
    }
}

private struct ModelCatalog: View {
    @ObservedObject var viewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var matches: [String] {
        query.isEmpty ? viewModel.discoveredModels : viewModel.discoveredModels.filter {
            $0.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("添加模型").font(.headline)
                Spacer()
                Button { viewModel.discoverModels() } label: {
                    Label("刷新列表", systemImage: "arrow.clockwise")
                }
                .disabled(viewModel.discoveryTask != nil)
            }
            HStack {
                TextField("搜索或手动输入模型 ID", text: $search)
                    .textFieldStyle(.roundedBorder)
                Button("手动添加") {
                    viewModel.addModel(query)
                    search = ""
                }
                .disabled(query.isEmpty || viewModel.models.ids.contains(query))
            }
            Divider()
            catalogContent.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Text("已添加 \(viewModel.models.ids.count) 个，返回设置后点「保存」。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }
            }
        }
        .buttonStyle(.bordered)
        .padding(16)
        .frame(width: 400, height: 340)
        .onAppear { viewModel.discoverModels() }
        .onDisappear { viewModel.cancelDiscovery() }
    }

    @ViewBuilder
    private var catalogContent: some View {
        if viewModel.discoveryTask != nil {
            ProgressView("正在获取模型列表…").controlSize(.small)
        } else if let error = viewModel.discoveryError {
            VStack(spacing: 6) {
                Text(error).lineLimit(4).foregroundStyle(.red).textSelection(.enabled)
                Text("仍可在上方手动添加模型。").foregroundStyle(.secondary)
            }
        } else if matches.isEmpty {
            Text("没有找到模型，可在上方手动添加。").foregroundStyle(.secondary)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(matches, id: \.self) { id in
                        let added = viewModel.models.ids.contains(id)
                        HStack {
                            Text(id).lineLimit(1).truncationMode(.middle).help(id)
                            Spacer()
                            Button(added ? "已添加" : "添加") { viewModel.addModel(id) }
                                .disabled(added).controlSize(.small)
                        }
                    }
                }
                .padding(.trailing, 8)
            }
        }
    }
}
