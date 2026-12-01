//
//  MPVPlaylistItem.swift
//  yina
//
//  Created by lhc on 23/8/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa

class MPVPlaylistItem: NSObject, Identifiable {

  /** Actually this is the path. Use `filename` to conform mpv API's naming. */
  var filename: String

  /** Local files keep their filename when playback discovers embedded titles. */
  var filenameForDisplay: String {
    if isNetworkResource { return title ?? filename }
    let name = NSString(string: filename).lastPathComponent
    return Preference.bool(for: .showExtensions) ? name : NSString(string: name).deletingPathExtension
  }

  var isCurrent: Bool
  var isPlaying: Bool
  var isNetworkResource: Bool

  var title: String?
  let playlistEntryID: Int64?

  init(filename: String, isCurrent: Bool, isPlaying: Bool, title: String?, playlistEntryID: Int64? = nil) {
    self.playlistEntryID = playlistEntryID
    self.filename = filename
    self.isCurrent = isCurrent
    self.isPlaying = isPlaying
    self.title = title
    self.isNetworkResource = Regex.url.matches(filename)
  }
}
