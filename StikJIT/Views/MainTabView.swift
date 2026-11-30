//
//  MainTabView.swift
//  StikJIT
//
//  Created by Stephen on 3/27/25.
//

import SwiftUI
import MapKit
import CoreLocation
import Combine

// MARK: - 跨 Tab 共享协调状态

struct PendingMapSelection: Equatable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let subtitle: String?

    static func == (lhs: PendingMapSelection, rhs: PendingMapSelection) -> Bool {
        lhs.id == rhs.id
    }
}

struct PendingRoutePlanRequest: Equatable {
    let id = UUID()
    let start: RouteSearchSelection
    let end: RouteSearchSelection
    let mode: RouteTravelMode

    static func == (lhs: PendingRoutePlanRequest, rhs: PendingRoutePlanRequest) -> Bool {
        lhs.id == rhs.id
    }
}

@MainActor
final class LocationTabCoordinator: ObservableObject {
    @Published var bookmarks: [LocationBookmark] = [] {
        didSet { saveBookmarks() }
    }
    @Published var currentUserLocation: CLLocationCoordinate2D?
    @Published var pendingSelection: PendingMapSelection?
    @Published var pendingRouteRequest: PendingRoutePlanRequest?

    private let bookmarksStorageKey = "locationBookmarks"
    private var isLoadingBookmarks = false

    init() {
        loadBookmarks()
    }

    func loadBookmarks() {
        guard let data = UserDefaults.standard.data(forKey: bookmarksStorageKey),
              let decoded = try? JSONDecoder().decode([LocationBookmark].self, from: data) else { return }
        isLoadingBookmarks = true
        bookmarks = decoded
        isLoadingBookmarks = false
    }

    func saveBookmarks() {
        guard !isLoadingBookmarks else { return }
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: bookmarksStorageKey)
        }
    }

    func addBookmark(name: String, coordinate: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookmark = LocationBookmark(
            name: trimmed.isEmpty ? String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude) : trimmed,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude
        )
        bookmarks.append(bookmark)
    }

    func removeBookmarks(at offsets: IndexSet) {
        bookmarks.remove(atOffsets: offsets)
    }
}

// MARK: - 主 Tab 容器（5 个独立 Tab 均保持准确选中高亮）

struct MainTabView: View {
    private static let locationTag = "location"
    private static let routeTag = "route"
    private static let bookmarksTag = "bookmarks"
    private static let searchTag = "search"
    private static let settingsTag = "settings"

    @State private var selection: String = Self.locationTag
    @State private var showRouteSearchSheet = false
    @StateObject private var coordinator = LocationTabCoordinator()

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack {
                LocationSimulationView(
                    coordinator: coordinator,
                    showRouteSearch: $showRouteSearchSheet
                )
            }
            .tabItem { Label("位置", systemImage: "location") }
            .tag(Self.locationTag)

            RouteSearchSheet(
                initialStart: nil,
                initialEnd: nil,
                initialTravelMode: .walking,
                currentUserLocation: coordinator.currentUserLocation,
                bookmarks: coordinator.bookmarks,
                isEmbeddedInTab: true
            ) { startSelection, endSelection, mode in
                coordinator.pendingRouteRequest = PendingRoutePlanRequest(
                    start: startSelection,
                    end: endSelection,
                    mode: mode
                )
                selection = Self.locationTag
            }
            .tabItem { Label("导航", systemImage: "point.topleft.down.curvedto.point.bottomright.up") }
            .tag(Self.routeTag)

            BookmarksView(bookmarks: $coordinator.bookmarks) { bookmark in
                coordinator.pendingSelection = PendingMapSelection(
                    coordinate: bookmark.coordinate,
                    title: bookmark.name,
                    subtitle: String(format: "%.6f, %.6f", bookmark.latitude, bookmark.longitude)
                )
                selection = Self.locationTag
            } onDelete: { offsets in
                coordinator.removeBookmarks(at: offsets)
            }
            .tabItem { Label("收藏", systemImage: "bookmark.fill") }
            .tag(Self.bookmarksTag)

            LocationSearchTabView(bookmarks: coordinator.bookmarks) { coordinate, title, subtitle in
                coordinator.pendingSelection = PendingMapSelection(
                    coordinate: coordinate,
                    title: title,
                    subtitle: subtitle
                )
                selection = Self.locationTag
            }
            .tabItem { Label("搜索", systemImage: "magnifyingglass") }
            .tag(Self.searchTag)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(Self.settingsTag)
        }
        .onChange(of: selection) { _, _ in
            playTabHaptic()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowPairingFilePicker"))) { _ in
            guard selection != Self.settingsTag else { return }
            selection = Self.settingsTag
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: NSNotification.Name("ShowPairingFilePicker"), object: nil)
            }
        }
    }

    private func playTabHaptic() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred(intensity: 0.7)
    }
}

// MARK: - 独立可滚动搜索页（解决键盘弹起空间受限，底栏稳稳高亮「搜索」）

private struct LocationSearchTabView: View {
    let bookmarks: [LocationBookmark]
    let onSelectLocation: (CLLocationCoordinate2D, String?, String?) -> Void

    @StateObject private var completer = LocationSearchCompleter()
    @State private var query = ""
    @State private var isResolving = false
    @State private var errorMessage: String?

    private var parsedCoordinate: CLLocationCoordinate2D? {
        parseCoordinateInput(query)
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if isResolving {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在解析位置…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let parsedCoordinate {
                    Section("坐标直达") {
                        Button {
                            let coordText = String(format: "%.6f, %.6f", parsedCoordinate.latitude, parsedCoordinate.longitude)
                            onSelectLocation(parsedCoordinate, "坐标位置", coordText)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "scope")
                                    .font(.title3)
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("跳转到坐标")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(String(format: "%.6f, %.6f", parsedCoordinate.latitude, parsedCoordinate.longitude))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !completer.results.isEmpty {
                    Section("搜索结果") {
                        ForEach(Array(completer.results.enumerated()), id: \.offset) { _, result in
                            Button {
                                resolve(result)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(result.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if !result.subtitle.isEmpty {
                                        Text(result.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !bookmarks.isEmpty {
                        Section("快捷收藏") {
                            ForEach(bookmarks) { bookmark in
                                Button {
                                    onSelectLocation(
                                        bookmark.coordinate,
                                        bookmark.name,
                                        String(format: "%.6f, %.6f", bookmark.latitude, bookmark.longitude)
                                    )
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "bookmark.fill")
                                            .foregroundStyle(.blue)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(bookmark.name)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                            Text(String(format: "%.6f, %.6f", bookmark.latitude, bookmark.longitude))
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        Section {
                            ContentUnavailableView(
                                "搜索地点或坐标",
                                systemImage: "magnifyingglass",
                                description: Text("输入地名、地址，或直接输入经纬度（如 39.9042, 116.4074）。")
                            )
                            .listRowBackground(Color.clear)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索地点或输入经纬度")
            .onChange(of: query) { _, newValue in
                errorMessage = nil
                completer.update(query: newValue)
            }
        }
    }

    private func resolve(_ completion: MKLocalSearchCompletion) {
        let title = completion.title
        let subtitle = completion.subtitle
        isResolving = true
        errorMessage = nil

        let request = MKLocalSearch.Request(completion: completion)
        MKLocalSearch(request: request).start { response, error in
            DispatchQueue.main.async {
                isResolving = false
                guard let item = response?.mapItems.first else {
                    errorMessage = error?.localizedDescription ?? "无法解析该位置。"
                    return
                }
                let resolvedTitle = title.isEmpty ? (item.name ?? "选中位置") : title
                let resolvedSubtitle = subtitle.isEmpty ? nil : subtitle
                onSelectLocation(item.placemark.coordinate, resolvedTitle, resolvedSubtitle)
            }
        }
    }
}

struct MainTabView_Previews: PreviewProvider {
    static var previews: some View {
        MainTabView()
    }
}
