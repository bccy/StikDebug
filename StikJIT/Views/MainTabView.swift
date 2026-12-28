//
//  MainTabView.swift
//  StikJIT
//
//  Created by Stephen on 3/27/25.
//

import SwiftUI

struct MainTabView: View {
    private static let locationTag = "location"
    private static let settingsTag = "settings"
    private static let actionRouteTag = "action-route"
    private static let actionBookmarksTag = "action-bookmarks"
    private static let actionSearchTag = "action-search"

    @State private var selection: String = Self.locationTag
    @State private var activeTab: String = Self.locationTag

    @State private var showBookmarks = false
    @State private var showRouteSearch = false
    @State private var searchRequested = false

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack {
                LocationSimulationView(
                    showBookmarks: $showBookmarks,
                    showRouteSearch: $showRouteSearch,
                    searchRequested: $searchRequested
                )
            }
            .tabItem { Label("位置", systemImage: "location") }
            .tag(Self.locationTag)

            // Fake tabs: they never actually switch pages. Tapping them is
            // intercepted below, which fires the action and reverts the
            // selection so no visible page change happens.
            Color.clear
                .tabItem { Label("导航", systemImage: "point.topleft.down.curvedto.point.bottomright.up") }
                .tag(Self.actionRouteTag)

            Color.clear
                .tabItem { Label("收藏", systemImage: "bookmark.fill") }
                .tag(Self.actionBookmarksTag)

            Color.clear
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                .tag(Self.actionSearchTag)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(Self.settingsTag)
        }
        .onChange(of: selection) { _, newValue in
            switch newValue {
            case Self.actionRouteTag:
                selection = Self.locationTag
                activeTab = Self.locationTag
                playButtonHaptic()
                showRouteSearch = true
            case Self.actionBookmarksTag:
                selection = Self.locationTag
                activeTab = Self.locationTag
                playButtonHaptic()
                showBookmarks = true
            case Self.actionSearchTag:
                selection = Self.locationTag
                activeTab = Self.locationTag
                playButtonHaptic()
                searchRequested = true
            default:
                activeTab = newValue
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showPairingFilePicker)) { _ in
            guard selection != Self.settingsTag else { return }
            selection = Self.settingsTag
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: .showPairingFilePicker, object: nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showOnDevicePairing)) { _ in
            guard selection != Self.settingsTag else { return }
            selection = Self.settingsTag
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: .showOnDevicePairing, object: nil)
            }
        }
    }

    private func playButtonHaptic() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred(intensity: 0.85)
    }
}

struct MainTabView_Previews: PreviewProvider {
    static var previews: some View {
        MainTabView()
    }
}
