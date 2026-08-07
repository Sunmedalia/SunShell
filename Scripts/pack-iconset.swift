import Foundation

struct IconChunk {
    var type: String
    var filename: String
}

func appendUInt32(_ value: Int, to data: inout Data) {
    var bigEndian = UInt32(value).bigEndian
    withUnsafeBytes(of: &bigEndian) { bytes in
        data.append(contentsOf: bytes)
    }
}

guard CommandLine.arguments.count == 3 else {
    FileHandle.standardError.write(Data("Usage: pack-iconset.swift <iconset> <output.icns>\n".utf8))
    exit(2)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
let chunks = [
    IconChunk(type: "icp4", filename: "icon_16x16.png"),
    IconChunk(type: "icp5", filename: "icon_32x32.png"),
    IconChunk(type: "ic07", filename: "icon_128x128.png"),
    IconChunk(type: "ic08", filename: "icon_256x256.png"),
    IconChunk(type: "ic09", filename: "icon_512x512.png"),
    IconChunk(type: "ic10", filename: "icon_512x512@2x.png"),
    IconChunk(type: "ic11", filename: "icon_16x16@2x.png"),
    IconChunk(type: "ic12", filename: "icon_32x32@2x.png"),
    IconChunk(type: "ic13", filename: "icon_128x128@2x.png"),
    IconChunk(type: "ic14", filename: "icon_256x256@2x.png")
]

var body = Data()
for chunk in chunks {
    let sourceURL = iconsetURL.appendingPathComponent(chunk.filename)
    let payload = try Data(contentsOf: sourceURL)
    body.append(contentsOf: chunk.type.utf8)
    appendUInt32(payload.count + 8, to: &body)
    body.append(payload)
}

var icns = Data("icns".utf8)
appendUInt32(body.count + 8, to: &icns)
icns.append(body)
try icns.write(to: outputURL, options: .atomic)
