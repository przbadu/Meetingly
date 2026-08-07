#!/usr/bin/env swift
//
// Generates the Ed25519 key pair that signs update downloads (FR-54).
//
//   swift Scripts/generate-update-key.swift
//
// The private key goes somewhere safe and never into the repository. The public key
// goes into Resources/Info.plist under MeetinglyUpdatePublicKey; a build without it
// refuses to install any update at all.
//
import CryptoKit
import Foundation

let key = Curve25519.Signing.PrivateKey()
let privatePath = FileManager.default.currentDirectoryPath + "/meetingly-update-key.private"

try key.rawRepresentation.base64EncodedString().write(
    toFile: privatePath, atomically: true, encoding: .utf8)
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privatePath)

print("Private key written to \(privatePath) (mode 600) - keep it out of the repository.")
print()
print("Public key, paste into Resources/Info.plist as MeetinglyUpdatePublicKey:")
print(key.publicKey.rawRepresentation.base64EncodedString())
