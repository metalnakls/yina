//
//  KeychainAccess.swift
//  yina
//
//  Created by Collider LI on 25/8/2018.
//  Copyright © 2018 lhc. All rights reserved.
//

import Foundation

class KeychainAccess {

  enum KeychainError: Error {
    case noResult
    case unhandledError(message: String)
    case unexpectedData
  }

  struct ServiceName: RawRepresentable {
    typealias RawValue = String
    var rawValue: String

    init(rawValue: String) {
      self.rawValue = rawValue
    }

    init(_ rawValue: String) {
      self.init(rawValue: rawValue)
    }

    static let openSubAccount = ServiceName(rawValue: "YINA OpenSubtitles Account")
    static let httpAuth = ServiceName(rawValue: "YINA Saved HTTP Password")
  }

  private static func passwordQuery(username: String?, service: ServiceName, server: String?, port: Int?) -> [String: Any] {
    var query: [String: Any] = [:]
    if let username { query[kSecAttrAccount as String] = username }
    if server != nil || port != nil {
      query[kSecClass as String] = kSecClassInternetPassword
      // The saved label identifies yina's Internet passwords. Only generic passwords have a service.
      query[kSecAttrLabel as String] = service.rawValue
      if let server { query[kSecAttrServer as String] = server }
      // Keychain stores an unspecified port as zero. Omitting it here would match all ports.
      query[kSecAttrPort as String] = port ?? 0
    } else {
      query[kSecClass as String] = kSecClassGenericPassword
      query[kSecAttrService as String] = service.rawValue
    }
    return query
  }

  static func write(username: String, password: String, forService serviceName: ServiceName, server: String? = nil, port: Int? = nil) throws {
    guard !AppEnvironment.isCleanStart else { return }
    var query = passwordQuery(username: username, service: serviceName, server: server, port: port)
    let data = Data(password.utf8)
    var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      query[kSecAttrLabel as String] = serviceName.rawValue
      query[kSecValueData as String] = data
      status = SecItemAdd(query as CFDictionary, nil)
    }

    // check result
    guard status != errSecItemNotFound else { throw KeychainError.noResult }
    guard status == errSecSuccess else {
      let message = (SecCopyErrorMessageString(status, nil) as String?) ?? ""
      throw KeychainError.unhandledError(message: message)
    }
  }

  static func read(username: String?, forService serviceName: ServiceName, server: String? = nil, port: Int? = nil) throws -> (username: String, password: String) {
    guard !AppEnvironment.isCleanStart else { throw KeychainError.noResult }
    var query = passwordQuery(username: username, service: serviceName, server: server, port: port)
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    query[kSecReturnAttributes as String] = true
    query[kSecReturnData as String] = true

    // initiate the search
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status != errSecItemNotFound else { throw KeychainError.noResult }
    guard status == errSecSuccess else {
      let message = (SecCopyErrorMessageString(status, nil) as String?) ?? ""
      throw KeychainError.unhandledError(message: message)
    }

    // get data
    guard let existingItem = item as? [String : Any],
      let passwordData = existingItem[kSecValueData as String] as? Data,
      let password = String(data: passwordData, encoding: String.Encoding.utf8),
      let account = existingItem[kSecAttrAccount as String] as? String
      else {
        throw KeychainError.unexpectedData
    }
    return (account, password)
  }

}

