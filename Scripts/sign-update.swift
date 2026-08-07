#!/usr/bin/env swift
//
// Signs a release artifact with the update private key, printing the base64
// signature for the appcast's sparkle:edSignature attribute.
//
//   swift Scripts/sign-update.swift <private-key-file> <file-to-sign>
//
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: sign-update.swift <key> <file>\n".utf8))
    exit(2)
}

let keyText = try String(contentsOfFile: arguments[1], encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard let keyData = Data(base64Encoded: keyText),
    let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
else {
    FileHandle.standardError.write(Data("could not read the private key\n".utf8))
    exit(1)
}

let payload = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
print(try key.signature(for: payload).base64EncodedString())
