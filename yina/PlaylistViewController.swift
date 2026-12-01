//
//  PlaylistViewController.swift
//  yina
//
//  Created by lhc on 17/8/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa

extension SidebarViewController.TabType {
  static let playlist = SidebarViewController.TabType(0, "playlist", .sf("music.note.list")!)
  static let chapters = SidebarViewController.TabType(1, "chapters", .sf("list.and.film")!)
}


class PlaylistViewController: SidebarViewController {
  override var sidebarType: SidebarController.ViewType {
    .playlist
  }
  override var leadingPrefKey: Preference.Key {
    .sidebarPlaylistDisplayAtLeading
  }

  override var allTabs: [SidebarViewController.TabType] {
    [.playlist, .chapters]
  }
  override var defaultTab: SidebarViewController.TabType {
    .playlist
  }

  override var isLeading: Bool {
    Preference.bool(for: leadingPrefKey)
  }

  override var isCompact: Bool {
    Preference.bool(for: .compactUI)
  }

  override func getTabView(for tab: SidebarViewController.TabType) -> SidebarPane {
    return switch tab {
    case .playlist: SidebarPlaylistPane(player: player)
    case .chapters: SidebarChaptersPane(player: player)
    default: fatalError()
    }
  }

}
