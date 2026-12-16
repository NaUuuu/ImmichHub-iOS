import SwiftUI

// MARK: - Native iOS 16 Wrapping Flow Layout (Zero GeometryReader Flicker)

struct FlowTagLayout: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var curX: CGFloat = 0
        var curY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if curX > 0 && curX + sz.width > maxWidth {
                maxRowWidth = max(maxRowWidth, curX - horizontalSpacing)
                curX = 0
                curY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            curX += sz.width + horizontalSpacing
            rowHeight = max(rowHeight, sz.height)
        }
        maxRowWidth = max(maxRowWidth, curX > 0 ? curX - horizontalSpacing : 0)
        return CGSize(width: min(maxWidth, maxRowWidth), height: curY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var curX = bounds.minX
        var curY = bounds.minY
        var rowHeight: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if curX > bounds.minX && curX + sz.width > bounds.maxX {
                curX = bounds.minX
                curY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: curX, y: curY), proposal: ProposedViewSize(sz))
            curX += sz.width + horizontalSpacing
            rowHeight = max(rowHeight, sz.height)
        }
    }
}

// MARK: - Redesigned Half-Sheet Category Filter Picker (Grouped Flow Cloud + Search + Sticky Active Bar)

private enum FilterTapMode: String, CaseIterable {
    case include = "include"
    case exclude = "exclude"
}

private enum FilterLayoutMode: String, CaseIterable {
    case grouped = "grouped"
    case byCount = "byCount"
}

struct ClassifyFilterPickerSheet: View {
    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    @Binding var statusResp: ClassifyStatusResponse?
    var onApplied: (ClassifyFilterState, Int) -> Void

    @State private var draftInclude: [String] = []
    @State private var draftExclude: [String] = []
    @State private var draftMatchMode: String = "smart"
    @State private var previewCount: Int = 0
    @State private var isPreviewLoading = false
    @State private var isApplying = false

    @State private var searchText: String = ""
    @State private var tapMode: FilterTapMode = .include
    @State private var layoutMode: FilterLayoutMode = .grouped
    @State private var showManageSheet = false
    @State private var previewTask: Task<Void, Never>?

    private let sectionOrder: [(String, String, String)] = [
        ("style", "画风", "paintbrush.pointed"),
        ("rating", "安全分级", "shield.lefthalf.filled"),
        ("nsfw", "NSFW 具体内容", "flame"),
        ("content", "内容与服饰", "tag"),
        ("dynamic", "动态发现", "sparkles"),
        ("custom", "自定义分类", "star"),
    ]

    private var allCategories: [ClassifyCategoryItem] {
        statusResp?.categories ?? []
    }

    private var catById: [String: ClassifyCategoryItem] {
        Dictionary(uniqueKeysWithValues: allCategories.map { ($0.id, $0) })
    }

    private var filteredCategories: [ClassifyCategoryItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeSet = Set(draftInclude).union(draftExclude)
        return allCategories.filter { c in
            guard c.enabled || activeSet.contains(c.id) else { return false }
            guard c.count > 0 || activeSet.contains(c.id) else { return false }
            if q.isEmpty { return true }
            return c.name.lowercased().contains(q) || c.id.lowercased().contains(q)
        }
    }

    private var matchModeLabel: String {
        switch draftMatchMode {
        case "all": return "严格全满足"
        case "any": return "任一满足"
        default: return "智能组合"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Sticky Top Controls: Search + Include/Exclude Mode + Layout Toggle
                VStack(spacing: 10) {
                    // Search bar
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.white.opacity(0.55))
                        TextField("搜索分类名称…", text: $searchText)
                            .font(.system(size: 14))
                            .foregroundColor(.white)
                            .submitLabel(.search)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundColor(.white.opacity(0.5))
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                    // Mode & Layout Switchers
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            modePill(title: "包含", icon: "checkmark", active: tapMode == .include, tint: .blue) {
                                Haptics.light()
                                tapMode = .include
                            }
                            modePill(title: "排除", icon: "minus.circle", active: tapMode == .exclude, tint: .red) {
                                Haptics.light()
                                tapMode = .exclude
                            }
                        }
                        .padding(3)
                        .background(Color.white.opacity(0.08), in: Capsule())

                        Spacer()

                        HStack(spacing: 2) {
                            modePill(title: "按分组", icon: nil, active: layoutMode == .grouped, tint: .white.opacity(0.24)) {
                                Haptics.light()
                                layoutMode = .grouped
                            }
                            modePill(title: "按数量", icon: nil, active: layoutMode == .byCount, tint: .white.opacity(0.24)) {
                                Haptics.light()
                                layoutMode = .byCount
                            }
                        }
                        .padding(3)
                        .background(Color.white.opacity(0.08), in: Capsule())
                    }

                    // Sticky Active Selection Bar (always visible at top when anything is selected!)
                    if !draftInclude.isEmpty || !draftExclude.isEmpty {
                        HStack(spacing: 6) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(draftInclude, id: \.self) { cid in
                                        selectedSummaryChip(
                                            name: catById[cid]?.name ?? cid,
                                            isExclude: false
                                        ) {
                                            Haptics.light()
                                            draftInclude.removeAll { $0 == cid }
                                            schedulePreview()
                                        }
                                    }
                                    ForEach(draftExclude, id: \.self) { cid in
                                        selectedSummaryChip(
                                            name: catById[cid]?.name ?? cid,
                                            isExclude: true
                                        ) {
                                            Haptics.light()
                                            draftExclude.removeAll { $0 == cid }
                                            schedulePreview()
                                        }
                                    }
                                }
                            }
                            Button("清空") {
                                Haptics.light()
                                draftInclude.removeAll()
                                draftExclude.removeAll()
                                schedulePreview()
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white.opacity(0.75))
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(Color.white.opacity(0.10), in: Capsule())
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 10)
                .background(Color(white: 0.08))

                Divider().opacity(0.25)

                // Scrollable Multi-Row Tag Cloud Body
                ScrollView {
                    if filteredCategories.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "tag.slash")
                                .font(.system(size: 30, weight: .light))
                                .foregroundColor(.white.opacity(0.35))
                            Text(allCategories.allSatisfy { $0.count == 0 } ? "尚未识别出分类，请点右上角「管理」查看进度" : "没有找到匹配的分类")
                                .font(.subheadline)
                                .foregroundColor(.white.opacity(0.55))
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                        .padding(.horizontal, 24)
                    } else if layoutMode == .byCount {
                        FlowTagLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                            ForEach(filteredCategories) { cat in
                                pickerTagChip(cat)
                            }
                        }
                        .padding(16)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(sectionOrder, id: \.0) { grpKey, grpTitle, grpIcon in
                                let items = filteredCategories.filter { $0.group == grpKey }
                                if !items.isEmpty {
                                    VStack(alignment: .leading, spacing: 9) {
                                        HStack(spacing: 5) {
                                            Image(systemName: grpIcon)
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundColor(.white.opacity(0.55))
                                            Text(grpTitle)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundColor(.white.opacity(0.72))
                                            Text("(\(items.count))")
                                                .font(.system(size: 11.5).monospacedDigit())
                                                .foregroundColor(.white.opacity(0.38))
                                        }
                                        FlowTagLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                                            ForEach(items) { cat in
                                                pickerTagChip(cat)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(16)
                    }
                }
                .background(Color.black)

                Divider().opacity(0.25)

                // Sticky Bottom Apply Bar
                HStack(spacing: 10) {
                    Menu {
                        Picker("匹配方式", selection: $draftMatchMode) {
                            Text("智能组合 (推荐)").tag("smart")
                            Text("严格全满足 (且)").tag("all")
                            Text("任一满足 (或)").tag("any")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(matchModeLabel)
                                .font(.system(size: 12.5, weight: .semibold))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .background(Color.white.opacity(0.10), in: Capsule())
                    }
                    .onChange(of: draftMatchMode) { _ in
                        schedulePreview()
                    }

                    Button {
                        Haptics.medium()
                        Task { await commitFilter() }
                    } label: {
                        HStack(spacing: 6) {
                            if isApplying {
                                ProgressView().tint(.white).scaleEffect(0.82)
                            }
                            if draftInclude.isEmpty && draftExclude.isEmpty {
                                Text("查看全部图片 (\(previewCount))")
                                    .font(.system(size: 15, weight: .semibold))
                            } else {
                                Text(isPreviewLoading ? "计算中…" : "应用筛选 (命中 \(previewCount) 张)")
                                    .font(.system(size: 15, weight: .semibold))
                            }
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color.blue, in: Capsule())
                    }
                    .disabled(isApplying)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(white: 0.08))
            }
            .navigationTitle("筛选分类")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.light()
                        showManageSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "gearshape")
                                .font(.system(size: 13, weight: .semibold))
                            Text("管理")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                    }
                }
            }
            .sheet(isPresented: $showManageSheet) {
                ClassifyManageSheet(statusResp: $statusResp) { updatedFilter, count in
                    draftInclude = updatedFilter.include
                    draftExclude = updatedFilter.exclude
                    draftMatchMode = updatedFilter.match_mode
                    previewCount = count
                    onApplied(updatedFilter, count)
                }
                .environmentObject(settings)
            }
            .onAppear {
                if let resp = statusResp {
                    draftInclude = resp.filter.include
                    draftExclude = resp.filter.exclude
                    draftMatchMode = resp.filter.match_mode.isEmpty ? "smart" : resp.filter.match_mode
                    previewCount = resp.filter.isActive ? resp.match_count : resp.status.total_assets
                }
            }
            .task {
                if let fresh = try? await HubAPI.shared.fetchClassifyStatus(settings: settings) {
                    await MainActor.run {
                        statusResp = fresh
                        if draftInclude.isEmpty && draftExclude.isEmpty && !fresh.filter.isActive {
                            previewCount = fresh.status.total_assets
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func modePill(title: String, icon: String?, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .bold))
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(active ? .white : .white.opacity(0.62))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(active ? tint : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func selectedSummaryChip(name: String, isExclude: Bool, onRemove: @escaping () -> Void) -> some View {
        Button(action: onRemove) {
            HStack(spacing: 4) {
                Image(systemName: isExclude ? "minus.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11))
                Text(name)
                    .font(.system(size: 12, weight: .semibold))
                    .strikethrough(isExclude)
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .opacity(0.8)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(isExclude ? Color.red.opacity(0.75) : Color.blue.opacity(0.85), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func pickerTagChip(_ cat: ClassifyCategoryItem) -> some View {
        let isInc = draftInclude.contains(cat.id)
        let isExc = draftExclude.contains(cat.id)

        let bg: Color = {
            if isInc { return Color.blue.opacity(0.85) }
            if isExc { return Color.red.opacity(0.68) }
            if cat.id == "rating:nsfw" { return Color.red.opacity(0.18) }
            if cat.id == "rating:suggestive" { return Color.orange.opacity(0.16) }
            return Color.white.opacity(0.10)
        }()
        let border: Color = {
            if isInc { return Color.blue }
            if isExc { return Color.red }
            if cat.id == "rating:nsfw" { return Color.red.opacity(0.45) }
            if cat.id == "rating:suggestive" { return Color.orange.opacity(0.40) }
            return Color.white.opacity(0.16)
        }()

        return HStack(spacing: 5) {
            if isInc {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
            } else if isExc {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .bold))
            }
            Text(cat.name)
                .font(.system(size: 13, weight: .medium))
                .strikethrough(isExc)
            Text("\(cat.count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundColor(.white.opacity(isInc || isExc ? 0.85 : 0.52))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(bg, in: Capsule())
        .overlay(Capsule().strokeBorder(border, lineWidth: 0.8))
        .contentShape(Capsule())
        .onTapGesture {
            Haptics.light()
            toggleDraft(cat.id, forceExclude: tapMode == .exclude)
        }
        .onLongPressGesture(minimumDuration: 0.35) {
            Haptics.medium()
            toggleDraft(cat.id, forceExclude: true)
        }
    }

    private func toggleDraft(_ catId: String, forceExclude: Bool) {
        if forceExclude {
            draftInclude.removeAll { $0 == catId }
            if draftExclude.contains(catId) {
                draftExclude.removeAll { $0 == catId }
            } else {
                draftExclude.append(catId)
            }
        } else {
            if draftExclude.contains(catId) {
                draftExclude.removeAll { $0 == catId }
            } else if draftInclude.contains(catId) {
                draftInclude.removeAll { $0 == catId }
            } else {
                draftInclude.append(catId)
            }
        }
        schedulePreview()
    }

    private func schedulePreview() {
        previewTask?.cancel()
        if draftInclude.isEmpty && draftExclude.isEmpty {
            previewCount = statusResp?.status.total_assets ?? 0
            isPreviewLoading = false
            return
        }
        let inc = draftInclude
        let exc = draftExclude
        let mode = draftMatchMode
        isPreviewLoading = true
        previewTask = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            if let cnt = try? await HubAPI.shared.previewClassifyFilter(
                settings: settings,
                include: inc,
                exclude: exc,
                matchMode: mode
            ) {
                await MainActor.run {
                    previewCount = cnt
                    isPreviewLoading = false
                }
            } else {
                await MainActor.run {
                    isPreviewLoading = false
                }
            }
        }
    }

    private func commitFilter() async {
        isApplying = true
        defer { isApplying = false }
        if let updated = try? await HubAPI.shared.updateClassifyFilter(
            settings: settings,
            include: draftInclude,
            exclude: draftExclude,
            matchMode: draftMatchMode
        ) {
            await MainActor.run {
                if var resp = statusResp {
                    resp.filter = updated.filter
                    resp.match_count = updated.match_count
                    statusResp = resp
                }
                onApplied(updated.filter, updated.match_count)
                dismiss()
            }
        }
    }
}

// MARK: - Classification Management Sheet (Scan Progress, Category Switches, Immich Tag Sync)

struct ClassifyManageSheet: View {
    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    @Binding var statusResp: ClassifyStatusResponse?
    var onFilterChanged: (ClassifyFilterState, Int) -> Void

    @State private var selectedGroup: String = "all"
    @State private var statusMsg: String?
    @State private var showFullRescanAlert = false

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
            .alert("全库重新识别？", isPresented: $showFullRescanAlert) {
                Button("取消", role: .cancel) {}
                Button("开始全库重扫") {
                    Task {
                        try? await HubAPI.shared.startClassifyScan(settings: settings, mode: "full")
                        await reloadStatus()
                    }
                }
            } message: {
                Text("将重新识别所有未锁定的图片，你手动修正并锁定的图片不会被覆盖。")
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
                    let etaMin = st.eta_sec > 0 ? " · 预计剩余约 \(max(1, st.eta_sec / 60)) 分钟" : ""
                    Text("本次 \(st.session_done)/\(st.session_total) · \(String(format: "%.1f", st.speed_ips)) 张/秒\(etaMin)")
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
                        Button(st.classified > 0 && st.pending > 0 ? "继续识别 (\(st.pending))" : "开始全库识别") {
                            Task {
                                try? await HubAPI.shared.startClassifyScan(settings: settings, mode: "incremental")
                                await reloadStatus()
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        Button("全库重扫") {
                            showFullRescanAlert = true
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

            Toggle("新图自动增量识别", isOn: Binding(
                get: { resp.settings.auto_classify_new },
                set: { val in
                    Task {
                        try? await HubAPI.shared.updateClassifySettings(settings: settings, autoClassifyNew: val)
                        await reloadStatus()
                    }
                }
            ))
        } header: {
            Text("同步与识别设置（与电脑端实时同步）")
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

// MARK: - Single-Asset Manual Category Correction Sheet (Instant FlowTagLayout + Live Refresh)

struct AssetCategoryEditorSheet: View {
    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    let assetId: String
    var onSaved: (AssetClassifyInfo) -> Void

    @State private var categories: [ClassifyCategoryItem]
    @State private var selected: Set<String>
    @State private var hasUserEdited = false
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var searchText = ""

    private let editorGroups: [(String, String)] = [
        ("style", "画风（单选）"),
        ("rating", "安全分级（单选）"),
        ("nsfw", "NSFW 具体内容"),
        ("content", "内容与服饰主题"),
        ("dynamic", "动态发现标签"),
        ("custom", "自定义分类"),
    ]

    init(
        assetId: String,
        initialCategories: [ClassifyCategoryItem],
        initialSelected: [String],
        onSaved: @escaping (AssetClassifyInfo) -> Void
    ) {
        self.assetId = assetId
        self.onSaved = onSaved
        _categories = State(initialValue: initialCategories)
        _selected = State(initialValue: Set(initialSelected))
    }

    private var filteredCategories: [ClassifyCategoryItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return categories.filter { cat in
            let visible = cat.enabled || selected.contains(cat.id)
            guard visible else { return false }
            if q.isEmpty { return true }
            return cat.name.lowercased().contains(q) || cat.id.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Quick search bar
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.5))
                    TextField("搜索分类…", text: $searchText)
                        .font(.system(size: 14))
                        .foregroundColor(.white)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundColor(.white.opacity(0.45))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 8)

                if categories.isEmpty && isLoading {
                    Spacer()
                    ProgressView("加载分类…")
                        .tint(.white)
                        .foregroundColor(.white.opacity(0.75))
                    Spacer()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            let list = filteredCategories
                            ForEach(editorGroups, id: \.0) { grp, title in
                                let items = list.filter { $0.group == grp }
                                if !items.isEmpty {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(title)
                                            .font(.system(size: 12.5, weight: .bold))
                                            .foregroundColor(.white.opacity(0.65))
                                        FlowTagLayout(spacing: 7, rowSpacing: 7) {
                                            ForEach(items) { cat in
                                                editorTagChip(cat)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 20)
                    }
                }
            }
            .background(Color(white: 0.08).ignoresSafeArea())
            .navigationTitle("修正图片分类 (\(selected.count))")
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
            .task {
                isLoading = categories.isEmpty
                let needCats = categories.isEmpty
                let currentSettings = settings
                let targetAssetId = assetId

                let statusTask = Task<ClassifyStatusResponse?, Never> {
                    guard needCats else { return nil }
                    return try? await HubAPI.shared.fetchClassifyStatus(settings: currentSettings)
                }
                let assetTask = Task<AssetClassifyInfo?, Never> {
                    return try? await HubAPI.shared.fetchAssetCategories(settings: currentSettings, assetId: targetAssetId)
                }

                let stResp = await statusTask.value
                let assetInfo = await assetTask.value
                await MainActor.run {
                    isLoading = false
                    if let cats = stResp?.categories, !cats.isEmpty {
                        categories = cats
                    }
                    if let info = assetInfo, !hasUserEdited {
                        selected = Set(info.categories.map { $0.id })
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func editorTagChip(_ cat: ClassifyCategoryItem) -> some View {
        let isOn = selected.contains(cat.id)
        let bg: Color = {
            if isOn { return Color.blue.opacity(0.86) }
            if cat.id == "rating:nsfw" { return Color.red.opacity(0.16) }
            if cat.id == "rating:suggestive" { return Color.orange.opacity(0.15) }
            return Color.white.opacity(0.10)
        }()
        let border: Color = {
            if isOn { return Color.blue }
            if cat.id == "rating:nsfw" { return Color.red.opacity(0.45) }
            if cat.id == "rating:suggestive" { return Color.orange.opacity(0.40) }
            return Color.white.opacity(0.16)
        }()

        return Button {
            toggle(cat)
        } label: {
            HStack(spacing: 5) {
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                }
                Text(cat.name)
                    .font(.system(size: 13.5, weight: isOn ? .semibold : .medium))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(bg, in: Capsule())
            .overlay(Capsule().strokeBorder(border, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func toggle(_ cat: ClassifyCategoryItem) {
        Haptics.light()
        hasUserEdited = true
        if !selected.contains(cat.id) && (cat.group == "style" || cat.group == "rating") {
            for other in categories where other.group == cat.group {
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
