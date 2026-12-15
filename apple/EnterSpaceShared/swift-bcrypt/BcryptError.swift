//
//  BcryptError.swift
//  EnterSpace
//
//  Created by Blaine Miller on 6/18/25.
//


public enum BcryptError: Error {
    case invalidSaltLength
    case invalidSalt
    case emptyPassword
    case invalidCost
    case passwordTooLong
}