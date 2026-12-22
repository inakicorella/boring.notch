//
//  TabSelectionView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-25.
//

import Defaults
import SwiftUI

struct TabModel: Identifiable {
    // Stable identity: visibleTabs is rebuilt on every render.
    var id: NotchViews { view }
    let label: String
    let icon: String
    let view: NotchViews
}

struct TabSelectionView: View {
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Default(.boringShelf) private var boringShelf
    @Default(.enableAgentsNotch) private var enableAgentsNotch
    @Default(.enableNotificationsNotch) private var enableNotificationsNotch
    @Default(.enableRecordingsTab) private var enableRecordingsTab
    @Namespace var animation

    private var visibleTabs: [TabModel] {
        var tabs: [TabModel] = [
            TabModel(label: "Home", icon: "house.fill", view: .home)
        ]
        if boringShelf {
            tabs.append(TabModel(label: "Shelf", icon: "tray.fill", view: .shelf))
        }
        if enableAgentsNotch {
            tabs.append(TabModel(label: "Agents", icon: "sparkles", view: .agents))
        }
        if enableNotificationsNotch {
            tabs.append(TabModel(label: "Notifications", icon: "bell.badge", view: .notifications))
        }
        if enableRecordingsTab {
            tabs.append(TabModel(label: "Recordings", icon: "waveform", view: .recordings))
        }
        return tabs
    }

    var body: some View {
        let tabs = visibleTabs
        HStack(spacing: 0) {
            ForEach(tabs) { tab in
                    // Five tabs at full width would run behind the camera notch.
                    TabButton(label: tab.label, icon: tab.icon, selected: coordinator.currentView == tab.view, padding: tabs.count > 4 ? 10.5 : 15) {
                        withAnimation(.smooth) {
                            coordinator.currentView = tab.view
                        }
                    }
                    .frame(height: 26)
                    .foregroundStyle(tab.view == coordinator.currentView ? .white : .gray)
                    .background {
                        if tab.view == coordinator.currentView {
                            Capsule()
                                .fill(coordinator.currentView == tab.view ? Color(nsColor: .secondarySystemFill) : Color.clear)
                                .matchedGeometryEffect(id: "capsule", in: animation)
                        } else {
                            Capsule()
                                .fill(coordinator.currentView == tab.view ? Color(nsColor: .secondarySystemFill) : Color.clear)
                                .matchedGeometryEffect(id: "capsule", in: animation)
                                .hidden()
                        }
                    }
            }
        }
        .clipShape(Capsule())
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}
