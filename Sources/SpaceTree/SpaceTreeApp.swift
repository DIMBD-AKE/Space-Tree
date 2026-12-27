import SwiftUI
import AppKit

@main
struct SpaceTreeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = BrowserModel()

    init() {
        if CommandLine.arguments.contains("--benchmark") {
            do { try Benchmark.run(CommandLine.arguments); exit(0) }
            catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
        }
    }

    var body: some Scene {
        WindowGroup {
            BrowserView(model: model)
                .frame(minWidth: 900, minHeight: 600)
                .preferredColorScheme(.dark)
                .onAppear {
                    delegate.model = model
                    guard model.rootURL == nil else { return }
                    if let index = CommandLine.arguments.firstIndex(of: "--open"), CommandLine.arguments.count > index + 1 {
                        model.prepareToOpen(URL(fileURLWithPath: CommandLine.arguments[index + 1]))
                    } else if let path = UserDefaults.standard.string(forKey: "lastFolder") {
                        model.prepareToOpen(URL(fileURLWithPath: path))
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("폴더 열기…", action: model.chooseFolder).keyboardShortcut("o")
            }
            CommandMenu("탐색") {
                Button("상위 폴더") { model.go(to: model.components.count - 1) }
                    .keyboardShortcut(.upArrow, modifiers: .command).disabled(model.components.isEmpty)
                Button("새로 고침", action: model.reload).keyboardShortcut("r").disabled(model.rootURL == nil)
                Button("Finder에서 보기") { model.reveal() }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("선택한 폴더 진입") { if let node = model.selectedNode { model.enter(node) } }
                    .keyboardShortcut(.return, modifiers: []).disabled(model.selectedNode?.isDirectory != true)
                Button("전체 디스크 접근 설정…") { model.showsAccessSetup = true }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: BrowserModel?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows { window.title = "Space Tree"; window.backgroundColor = NSColor(red: 0.055, green: 0.07, blue: 0.10, alpha: 1) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidBecomeActive(_ notification: Notification) { model?.refreshDiskSpace() }
    func applicationWillTerminate(_ notification: Notification) { model?.shutdown() }
}

private enum Theme {
    static let background = Color(red: 0.055, green: 0.07, blue: 0.10)
    static let panel = Color(red: 0.085, green: 0.10, blue: 0.14)
    static let muted = Color(red: 0.52, green: 0.57, blue: 0.65)
    static let accent = Color(red: 0.58, green: 0.81, blue: 0.67)
    static let line = Color.white.opacity(0.075)
}

private struct ValueTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: String

    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 14, *) {
            content.contentTransition(.numericText())
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: value)
        } else {
            content.contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: value)
        }
    }
}

struct BrowserView: View {
    @ObservedObject var model: BrowserModel

    var body: some View {
        VStack(spacing: 0) {
            header
            if model.rootURL != nil {
                Divider().overlay(Theme.line)
                breadcrumbs
                if let root = model.currentNode {
                    stats(root)
                    explorer(root)
                } else if model.isScanning {
                    Spacer()
                    ProgressView().controlSize(.large)
                    Text("폴더를 분석하고 있습니다").font(.title3).padding(.top, 16)
                    Text("\(model.scannedCount.formatted())개 항목 탐색 · 파일 내용은 읽지 않습니다")
                        .foregroundStyle(Theme.muted).padding(.top, 2)
                    Button("스캔 중지", action: model.cancelScan).padding(.top, 12)
                    Spacer()
                } else {
                    Spacer()
                    Image(systemName: "folder.badge.questionmark").font(.system(size: 40)).foregroundStyle(Theme.muted)
                    Text("아직 분석 결과가 없습니다").font(.title2).padding(12)
                    Button("다른 폴더 열기", action: model.chooseFolder)
                    Spacer()
                }
                status
            } else { welcome }
        }
        .background(Theme.background)
        .tint(Theme.accent)
        .sheet(isPresented: $model.showsAccessSetup) { accessSetup }
    }

    private var header: some View {
        HStack(spacing: 13) {
            Image(systemName: "square.split.2x2.fill")
                .font(.system(size: 24)).foregroundStyle(Theme.accent)
                .frame(width: 40, height: 40).background(Theme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 3) {
                Text("Space Tree").font(.system(size: 20, weight: .semibold))
                Text("YOUR FILES, IN PERSPECTIVE").font(.system(size: 8, weight: .medium, design: .monospaced))
                    .tracking(1.8).foregroundStyle(Theme.muted)
            }
            Spacer()
            if model.rootURL != nil {
                HStack(spacing: 6) {
                    Circle().fill(model.isWatching ? Theme.accent : Theme.muted).frame(width: 6, height: 6)
                    Text(model.isWatching ? "자동 추적 중" : "추적 중지").font(.system(size: 11))
                }.foregroundStyle(Theme.muted).padding(.trailing, 12)
                Button(action: model.reload) { Image(systemName: "arrow.clockwise").frame(width: 20, height: 20) }
                    .buttonStyle(.plain).help("새로 고침 (⌘R)")
            }
            Button(action: model.chooseFolder) { Label("폴더 열기", systemImage: "folder.badge.plus").padding(.horizontal, 7).padding(.vertical, 4) }
                .buttonStyle(.bordered)
        }.padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 22)
    }

    private var breadcrumbs: some View {
        HStack(spacing: 12) {
            Button { model.go(to: model.components.count - 1) } label: { Image(systemName: "arrow.up").font(.system(size: 12)) }
                .buttonStyle(.plain).disabled(model.components.isEmpty).help("상위 폴더 (⌘↑)")
            Rectangle().fill(Theme.line).frame(width: 1, height: 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 9) {
                    Image(systemName: "internaldrive").foregroundStyle(Theme.muted)
                    Button(model.rootURL?.lastPathComponent.isEmpty == false ? model.rootURL!.lastPathComponent : "/") { model.go(to: 0) }
                        .buttonStyle(.plain)
                    ForEach(Array(model.components.enumerated()), id: \.offset) { index, component in
                        Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(Theme.muted)
                        Button(component) { model.go(to: index + 1) }.buttonStyle(.plain)
                    }
                }.font(.system(size: 12))
            }
            Button { model.reveal() } label: { Label("Finder", systemImage: "arrow.up.forward.square").font(.system(size: 11)) }
                .buttonStyle(.bordered).help("선택한 항목 또는 현재 폴더를 Finder에서 보기 (⇧⌘R)")
            Button {
                guard let path = model.currentURL?.path else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            } label: { Label("경로 복사", systemImage: "doc.on.doc").font(.system(size: 11)) }
                .buttonStyle(.bordered).disabled(model.currentURL == nil)
                .help("현재 폴더의 전체 경로를 클립보드에 복사")
        }.padding(.horizontal, 28).padding(.vertical, 17)
    }

    private func stats(_ node: FileNode) -> some View {
        let overview = model.volumeOverview
        let macEstimate = overview?.isStartupDisk == true ? overview?.estimatedUsed : nil
        let value = formatBytes(macEstimate ?? overview?.mappedCapacity ?? node.allocatedBytes)
        let folderTitle = node.pendingFolderCount > 0 ? "폴더 사용 · 부분 결과" : "폴더 사용"
        let diskTitle = overview?.isStartupDisk == true || overview?.volumeUsed == nil ? "디스크 점유" : "볼륨 사용"
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(macEstimate != nil ? "Mac 사용 공간 · 추정" : (overview != nil ? diskTitle : folderTitle))
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.muted)
                Text(value).font(.system(size: 30, weight: .medium, design: .rounded)).tracking(-1)
                    .monospacedDigit().modifier(ValueTransition(value: value)).fixedSize(horizontal: true, vertical: false)
                if let overview {
                    Text("전체 \(formatBytes(overview.total))").font(.system(size: 10)).foregroundStyle(Theme.muted)
                }
            }.help(macEstimate != nil
                ? "전체 용량에서 macOS가 회수 예상 공간을 포함해 계산한 사용 가능 공간을 뺀 추정치입니다."
                : "현재 화면 범위의 저장 공간 사용량입니다.")
            Rectangle().fill(Theme.line).frame(width: 1, height: 46)
            if let overview {
                let pending = node.pendingFolderCount > 0
                statCard(pending ? "스캔한 파일 · 부분" : "스캔한 파일", value: formatBytes(node.allocatedBytes))
                if let volumeUsed = overview.volumeUsed {
                    let difference = volumeUsed - node.allocatedBytes
                    statCard(!pending && difference < 0 ? "볼륨보다 큰 파일 합계" : "볼륨 내 미집계",
                             value: pending ? "분석 중" : formatBytes(abs(difference)))
                        .help("macOS가 보고한 볼륨 사용량 \(formatBytes(volumeUsed))과 스캔한 파일 합계의 차이입니다. 접근 제한, 파일시스템 메타데이터, 스냅샷, 공유 블록 등이 영향을 줍니다.")
                }
                if let other = overview.otherContainerUsage, other > 0 {
                    statCard("컨테이너의 기타 공간", value: formatBytes(other))
                        .help("같은 컨테이너의 다른 볼륨과 공용 메타데이터에 쓰인 공간입니다.")
                }
            } else {
                statCard("파일", value: node.fileCount.formatted())
                statCard("하위 폴더", value: max(0, node.folderCount - 1).formatted())
                if let space = model.diskSpace {
                    statCard("볼륨 사용", value: space.volumeUsed.map(formatBytes) ?? "확인 불가")
                }
            }
            if let space = model.diskSpace {
                statCard("디스크 회수 예상", value: space.reclaimableEstimate.map(formatBytes) ?? "확인 불가")
                    .help("macOS가 캐시 등을 정리해 추가 확보할 수 있다고 추정한 공간입니다. 회수 예상이 포함된 사용량은 \(space.estimatedUsed.map(formatBytes) ?? "확인 불가")입니다.")
            }
        }.padding(.horizontal, 28).padding(.top, 10).padding(.bottom, 20)
    }

    private func statCard(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 9)).foregroundStyle(Theme.muted)
            Text(value).font(.system(size: 16, weight: .medium, design: .rounded))
                .monospacedDigit().modifier(ValueTransition(value: value))
                .foregroundStyle(Color.white.opacity(0.85))
        }.lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 64, alignment: .topLeading)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.line))
    }

    private func explorer(_ node: FileNode) -> some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("공간 지도").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if model.volumeOverview?.isStartupDisk == true {
                        Link("Mac 저장 공간 열기", destination: URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!)
                            .font(.system(size: 10))
                    }
                }
                storageMap(node)
                HStack(spacing: 14) {
                    ForEach(FileCategory.allCases, id: \.self) { category in
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2).fill(Color(nsColor: category.nsColor)).frame(width: 6, height: 6)
                            Text(category.rawValue).font(.system(size: 9)).foregroundStyle(Theme.muted)
                        }
                    }
                }.padding(.top, 3)
            }.padding(18).frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 0) {
                HStack {
                    Text("폴더 내용").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("\(model.rows.count.formatted())개").font(.system(size: 10)).foregroundStyle(Theme.muted)
                }.padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 14)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                    TextField("이 폴더에서 이름 검색", text: $model.query).textFieldStyle(.plain).font(.system(size: 11))
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted) }
                            .buttonStyle(.plain).accessibilityLabel("검색 지우기")
                    }
                }.padding(9).background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.horizontal, 12).padding(.bottom, 12)
                HStack {
                    Text("이름")
                    Spacer()
                    Text("용량 ↓")
                }.font(.system(size: 9)).foregroundStyle(Theme.muted).padding(.horizontal, 18).padding(.bottom, 8)
                FileListView(nodes: model.rows, selected: model.selectedName,
                    select: { model.selectedName = $0?.name }, activate: model.enter, reveal: { model.reveal($0) })
                Text("폴더는 더블 클릭 또는 Return으로 진입")
                    .font(.system(size: 9)).foregroundStyle(Theme.muted).padding(12)
            }.frame(minWidth: 280, idealWidth: 320, maxWidth: 400).background(Theme.panel.opacity(0.65))
        }.background(Theme.panel.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
            .padding(.horizontal, 28).padding(.bottom, 18)
    }

    private func storageMap(_ node: FileNode) -> some View {
        let capacity = model.volumeOverview?.mappedCapacity ?? 0
        let unmapped = node.pendingFolderCount == 0 && model.query.isEmpty
            ? (model.volumeOverview?.unmappedUsage(scanned: node.allocatedBytes) ?? 0) : 0
        return GeometryReader { geometry in
            let gapHeight = capacity > 0 ? geometry.size.height * CGFloat(unmapped) / CGFloat(capacity) : 0
            VStack(spacing: 0) {
                if gapHeight < geometry.size.height {
                    fileMap(node).frame(height: geometry.size.height - gapHeight)
                }
                if unmapped > 0 {
                    let label = "스캔 외 사용 공간 \(formatBytes(unmapped))"
                    RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08))
                        .overlay {
                            if gapHeight >= 22 {
                                Text(label).font(.system(size: 11)).foregroundStyle(Theme.muted)
                            }
                        }.frame(height: gapHeight)
                        .accessibilityLabel(label)
                        .help("macOS가 보고한 실제 점유 공간 중 지도에서 파일로 나타낼 수 없는 차이입니다.")
                }
            }
        }
    }

    @ViewBuilder private func fileMap(_ node: FileNode) -> some View {
        if model.rows.contains(where: { $0.allocatedBytes > 0 }) {
            TreemapView(nodes: model.rows, scope: model.currentURL, selected: model.selectedName,
                        activate: model.enter, reveal: { model.reveal($0) })
        } else {
            VStack(spacing: 12) {
                Image(systemName: node.isPendingScan ? "hourglass" : (model.query.isEmpty ? "folder" : "magnifyingglass")).font(.system(size: 30))
                Text(node.isPendingScan ? "이 폴더를 분석하고 있습니다" : (model.query.isEmpty ? "표시할 용량이 없습니다" : "일치하는 항목이 없습니다"))
                Text(node.isPendingScan ? "분석이 끝난 폴더는 바로 탐색할 수 있습니다." : "빈 파일과 폴더도 오른쪽 목록에서 탐색할 수 있습니다.").font(.system(size: 11))
            }.foregroundStyle(Theme.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var status: some View {
        HStack(spacing: 7) {
            if model.isScanning {
                ProgressView().controlSize(.mini)
                Text("분석 중 · \(model.scannedCount.formatted())개 항목")
                Button("중지", action: model.cancelScan).buttonStyle(.plain).foregroundStyle(Theme.accent)
            } else if let message = model.message {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                Text(message).lineLimit(1).help(message)
            } else {
                Image(systemName: "checkmark.circle").foregroundStyle(Theme.accent)
                Text(String(format: "최근 스캔 %.0f ms · %@개 항목", model.lastScanSeconds * 1000, model.lastVisited.formatted()))
            }
            if let root = model.root, root.unreadableCount > 0 {
                Text("· 읽지 못한 항목 \(root.unreadableCount)개").foregroundStyle(.orange)
                    .help("macOS 개인정보 보호로 접근할 수 없는 폴더는 제외됩니다. 필요한 경우 시스템 설정에서 전체 디스크 접근 권한을 허용하세요.")
                Button("접근 설정") { model.showsAccessSetup = true }.buttonStyle(.plain).foregroundStyle(Theme.accent)
            }
            if let root = model.root, root.excludedVolumeCount > 0 {
                Text("· 다른 볼륨 \(root.excludedVolumeCount)개 제외")
                    .help("마운트된 디스크 이미지나 다른 볼륨은 중복 합산하지 않습니다. 해당 볼륨을 직접 선택하면 분석할 수 있습니다.")
            }
            Spacer()
            Text("읽기 전용 · 메타데이터만 분석").foregroundStyle(Theme.muted)
        }.font(.system(size: 9)).foregroundStyle(Theme.muted)
            .padding(.horizontal, 28).padding(.vertical, 11).background(Color.black.opacity(0.16))
    }

    private var welcome: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "square.split.2x2.fill").font(.system(size: 64, weight: .ultraLight)).foregroundStyle(Theme.accent)
                .padding(.bottom, 10)
            Text("파일 공간을 한눈에.").font(.system(size: 34, weight: .medium)).tracking(-1)
            Text("큰 폴더를 찾고, 안으로 들어가고, 변화를 따라가세요.")
                .font(.system(size: 14)).foregroundStyle(Theme.muted)
            Button(action: model.chooseFolder) { Label("폴더 선택해 분석하기", systemImage: "folder").padding(.horizontal, 14).padding(.vertical, 8) }
                .buttonStyle(.borderedProminent).foregroundStyle(Theme.background).padding(.top, 9)
            HStack(spacing: 22) {
                quickFolder("디스크", symbol: "internaldrive", url: URL(fileURLWithPath: "/System/Volumes/Data"))
                quickFolder("홈", symbol: "house", url: FileManager.default.homeDirectoryForCurrentUser)
                quickFolder("다운로드", symbol: "arrow.down.circle", url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"))
                quickFolder("응용 프로그램", symbol: "square.grid.2x2", url: URL(fileURLWithPath: "/Applications"))
            }.padding(.top, 6)
            Spacer()
            HStack(spacing: 25) {
                Label("빠른 네이티브 스캔", systemImage: "bolt")
                Label("실시간 변경 추적", systemImage: "waveform.path")
                Label("파일 내용 읽지 않음", systemImage: "lock")
            }.font(.system(size: 11)).foregroundStyle(Theme.muted).padding(.bottom, 32)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var accessSetup: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("전체 디스크 접근", systemImage: "externaldrive.badge.checkmark")
                .font(.system(size: 22, weight: .semibold))
            Text("휴지통과 보호된 폴더까지 분석하려면 Space Tree에 전체 디스크 접근을 한 번 허용하세요. 폴더별 권한 요청도 줄일 수 있습니다.")
            Text("1. 아래 버튼으로 시스템 설정을 엽니다.\n2. ‘전체 디스크 접근’ 목록에 Finder에서 선택된 Space Tree.app을 추가하고 켭니다.\n3. macOS가 재실행을 요청하면 앱을 다시 열어 분석을 시작하세요.")
                .font(.system(size: 12)).foregroundStyle(Theme.muted).lineSpacing(6)
            Text("이 앱은 파일 내용이나 파일을 변경하지 않습니다. macOS의 권한은 사용자가 직접 허용해야 하며, 일부 시스템 보호 영역은 계속 제외될 수 있습니다.")
                .font(.system(size: 11)).foregroundStyle(Theme.muted)
            if let error = model.accessSetupError { Text(error).font(.system(size: 11)).foregroundStyle(.orange) }
            HStack {
                Button("나중에") { model.showsAccessSetup = false }
                Spacer()
                Button("설정 열기", action: model.openAccessSettings)
                Button("설정 완료 · 분석 시작", action: model.finishAccessSetup).buttonStyle(.borderedProminent)
            }
        }.padding(28).frame(width: 520)
    }

    private func quickFolder(_ name: String, symbol: String, url: URL) -> some View {
        Button { model.prepareToOpen(url) } label: { Label(name, systemImage: symbol).font(.system(size: 11)).foregroundStyle(Theme.muted) }
            .buttonStyle(.plain)
    }
}
