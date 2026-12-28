//
//  MainTabView.swift
//  StikJIT
//
//  Created by Stephen on 3/27/25.
//

import SwiftUI

struct MainTabView: View {
    private static let locationTag = "location"
    private static let actionRouteTag = "action-route"
    private static let actionBookmarksTag = "action-bookmarks"
    private static let actionSearchTag = "action-search"
    private static let actionSettingsTag = "action-settings"

    @State private var selection: String = Self.locationTag

    @State private var showBookmarks = false
    @State private var showRouteSearch = false
    @State private var searchRequested = false
    @State private var showSettings = false

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack {
                LocationSimulationView(
                    showBookmarks: $showBookmarks,
                    showRouteSearch: $showRouteSearch,
                    searchRequested: $searchRequested,
                    showSettings: $showSettings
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

            Color.clear
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(Self.actionSettingsTag)
        }
        .onChange(of: selection) { _, newValue in
            switch newValue {
            case Self.actionRouteTag:
                selection = Self.locationTag
                playButtonHaptic()
                showRouteSearch = true
            case Self.actionBookmarksTag:
                selection = Self.locationTag
                playButtonHaptic()
                showBookmarks = true
            case Self.actionSearchTag:
                selection = Self.locationTag
                playButtonHaptic()
                searchRequested = true
            case Self.actionSettingsTag:
                selection = Self.locationTag
                playButtonHaptic()
                showSettings = true
            default:
                break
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
