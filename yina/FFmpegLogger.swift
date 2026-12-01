//
//  FFmpegControllerLogger.swift
//  yina
//
//  Created by low-batt on 5/22/23.
//  Copyright © 2023 lhc. All rights reserved.
//

import Foundation

// C entry points let the Objective-C decoder log without importing the generated
// interface for every Swift class in the application.
@c(YINAFFmpegLogDebug)
func ffmpegLogDebug(_ message: UnsafePointer<CChar>) {
  Logger.log(String(cString: message), subsystem: Logger.Sub.ffmpeg)
}

@c(YINAFFmpegLogError)
func ffmpegLogError(_ message: UnsafePointer<CChar>) {
  Logger.log(String(cString: message), level: .error, subsystem: Logger.Sub.ffmpeg)
}

@c(YINAFFmpegLogWarning)
func ffmpegLogWarning(_ message: UnsafePointer<CChar>) {
  Logger.log(String(cString: message), level: .warning, subsystem: Logger.Sub.ffmpeg)
}

extension Logger.Sub {
  static let ffmpeg = Logger.makeSubsystem("ffmpeg", ["cpu"])
}
