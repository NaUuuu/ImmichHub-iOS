import SwiftUI

struct ClassifyManageSheet: View {
    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    @Binding var statusResp: ClassifyStatusResponse?
    var onFilterChanged: (ClassifyFilterState, Int) -> Void

    @State private var selectedGroup: String = "all"
    @State private var busy = false
    @State private var statusMsg: String?

    private let groupOptions: [(String, String)] = [
        ("all", "按数量排序"),
        ("style", "画风"),
        ("rating", "分级"),
        ("nsfw", "NSFW"),
        ("content", "内容"),
        ("dynamic", "动态"),
        ("custom", "自定义"),
    ]

    private func groupLabel(_ g: String) -> String {
        switch g {
        case "style": return "画风"
        case "rating": return "分级"
        case "nsfw": return "NSFW"
        case "content": return "内容"
        case "dynamic": return "动态"
        case "custom": return "自定义"
        default: return g
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let resp = statusResp {
                    scanSection(resp.status)
                    settingsSection(resp)
                    categoriesSection(resp)
                } else {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在读取分类状态…")
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("智能分类管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await reloadStatus() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .task {
                await reloadStatus()
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func scanSection(_ st: ClassifyScanStatus) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(st.running ? "RTX GPU 识别中 (\(st.provider ?? "GPU"))" : (st.classified >= st.total_assets && st.total_assets > 0 ? "全库识别已完成" : "就绪（空闲 0 占用）"))
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(st.classified) / \(st.total_assets)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }

                let progress: Double = {
                    if st.running && st.session_total > 0 {
                        return min(1.0, Double(st.session_done) / Double(st.session_total))
                    }
                    return st.total_assets > 0 ? min(1.0, Double(st.classified) / Double(st.total_assets)) : 0
                }()
                ProgressView(value: progress)
                    .tint(.blue)

                if st.running {
                    Text("本次 \(st.session_done)/\(st.session_total) · \(String(format: "%.1f", st.speed_ips)) 张/秒")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if let err = st.last_error, !err.isEmpty {
                    Text(err).font(.caption).foregroundColor(.red)
                }

                HStack(spacing: 10) {
                    if st.running {
                        Button("暂停扫描", role: .destructive) {
                            Task {
                                try? await HubAPI.shared.pauseClassifyScan(settings: settings)
                                await reloadStatus()
                            }
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button(st.classified > 0 && st.pending > 0 ? "继续识别 (\(st.pending))" : "开始识别") {
                            Task {
                                try? await HubAPI.shared.startClassifyScan(settings: settings, mode: "incremental")
                                await reloadStatus()
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        Button("抽样 100 张") {
                            Task {
                                try? await HubAPI.shared.startClassifyScan(settings: settings, mode: "sample", limit: 100)
                                await reloadStatus()
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 4)
        } header: {
            Text("识别进度")
        } footer: {
            if let msg = statusMsg {
                Text(msg)
            }
        }
    }

    @ViewBuilder
    private func settingsSection(_ resp: ClassifyStatusResponse) -> some View {
        Section {
            Toggle(isOn: Binding(
                get: { resp.settings.sync_immich_tags },
                set: { val in
                    Task {
                        try? await HubAPI.shared.updateClassifySettings(settings: settings, syncImmichTags: val)
                        statusMsg = val ? "已开启 Immich 标签同步（后台自动写入）" : "已关闭 Immich 标签同步"
                        await reloadStatus()
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步写入 Immich 标签")
                    Text("仅写入 分类/分级/NSFW/内容 前缀，绝不碰原有标签")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            if resp.settings.sync_immich_tags {
                Button("立即全量同步标签到 Immich") {
                    Task {
                        try? await HubAPI.shared.syncClassifyImmichTags(settings: settings, forceAll: true)
                        statusMsg = "已触发后台同步标签"
                        await reloadStatus()
                    }
                }
            }

            Toggle("自动发现精选新分类", isOn: Binding(
                get: { resp.settings.enable_dynamic },
                set: { val in
                    Task {
                        try? await HubAPI.shared.updateClassifySettings(settings: settings, enableDynamic: val)
                        await reloadStatus()
                    }
                }
            ))

            Picker("多选匹配方式", selection: Binding(
                get: { resp.filter.match_mode },
                set: { newMode in
                    Task {
                        if let updated = try? await HubAPI.shared.updateClassifyFilter(
                            settings: settings,
                            include: resp.filter.include,
                            exclude: resp.filter.exclude,
                            matchMode: newMode
                        ) {
                            onFilterChanged(updated.filter, updated.match_count)
                            await reloadStatus()
                        }
                    }
                }
            )) {
                Text("智能组合 (推荐)").tag("smart")
                Text("严格全满足 (且)").tag("all")
                Text("任一满足 (或)").tag("any")
            }
        } header: {
            Text("同步与筛选设置（与电脑端实时同步）")
        }
    }

    @ViewBuilder
    private func categoriesSection(_ resp: ClassifyStatusResponse) -> some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(groupOptions, id: \.0) { grp, title in
                        Button {
                            selectedGroup = grp
                        } label: {
                            Text(title)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(selectedGroup == grp ? Color.blue : Color.white.opacity(0.1), in: Capsule())
                                .foregroundColor(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }

            let items = resp.categories.filter { selectedGroup == "all" || $0.group == selectedGroup }
            ForEach(items) { cat in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(cat.name)
                                .font(.subheadline.weight(.medium))
                            Text(groupLabel(cat.group))
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundColor(.secondary)
                        }
                        Text("\(cat.count) 张")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { cat.enabled },
                        set: { val in
                            Task {
                                try? await HubAPI.shared.toggleClassifyCategory(settings: settings, id: cat.id, enabled: val)
                                await reloadStatus()
                            }
                        }
                    ))
                    .labelsHidden()
                }
            }
        } header: {
            Text("分类开关（默认按图片数量从多到少排序）")
        }
    }

    private func reloadStatus() async {
        if let fresh = try? await HubAPI.shared.fetchClassifyStatus(settings: settings) {
            await MainActor.run {
                statusResp = fresh
            }
        }
    }
}

struct AssetCategoryEditorSheet: View {
    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    let assetId: String
    let allCategories: [ClassifyCategoryItem]
    let initialSelected: [String]
    var onSaved: (AssetClassifyInfo) -> Void

    @State private var selected: Set<String> = []
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            List {
                let groups: [(String, String)] = [
                    ("style", "画风（单选）"),
                    ("rating", "安全分级（单选）"),
                    ("nsfw", "NSFW 具体内容"),
                    ("content", "内容与服饰主题"),
                    ("dynamic", "动态发现标签"),
                    ("custom", "自定义分类"),
                ]
                ForEach(groups, id: \.0) { grp, title in
                    let items = allCategories.filter { $0.group == grp && ($0.enabled || selected.contains($0.id)) }
                    if !items.isEmpty {
                        Section(title) {
                            ForEach(items) { cat in
                                Button {
                                    toggle(cat)
                                } label: {
                                    HStack {
                                        Text(cat.name)
                                            .foregroundColor(.primary)
                                        Spacer()
                                        if selected.contains(cat.id) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundColor(.blue)
                                        } else {
                                            Image(systemName: "circle")
                                                .foregroundColor(.secondary.opacity(0.5))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("修正图片分类")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isSaving ? "保存中…" : "保存并锁定") {
                        Task { await save() }
                    }
                    .disabled(isSaving)
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                selected = Set(initialSelected)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func toggle(_ cat: ClassifyCategoryItem) {
        Haptics.selection()
        if !selected.contains(cat.id) && (cat.group == "style" || cat.group == "rating") {
            for other in allCategories where other.group == cat.group {
                selected.remove(other.id)
            }
        }
        if selected.contains(cat.id) {
            selected.remove(cat.id)
        } else {
            selected.insert(cat.id)
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        if let info = try? await HubAPI.shared.updateAssetCategories(
            settings: settings,
            assetId: assetId,
            categories: Array(selected),
            lock: true
        ) {
            await MainActor.run {
                onSaved(info)
                dismiss()
            }
        }
    }
}
