// What the app binary links, and so loads at launch. StoreKit and
// AuthenticationServices load only with the embedded frameworks that need
// them (InfluxPurchases, InfluxMetrics, InfluxWebSignIn), after the first
// screen or on first use.
import Foundation
import MachO
import Testing

/// The libraries an executable names in its load commands
/// (`LC_LOAD_DYLIB`, `LC_LOAD_WEAK_DYLIB`, `LC_REEXPORT_DYLIB`), in every
/// slice of a universal file.
func linkedLibraries(of url: URL) throws -> [String] {
    let data = try Data(contentsOf: url)
    func read<T>(_ type: T.Type, at offset: Int) -> T {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
    }
    var slices: [Int] = []
    let magic = read(UInt32.self, at: 0)
    if magic == FAT_CIGAM || magic == FAT_MAGIC {
        let count = Int(UInt32(bigEndian: read(UInt32.self, at: 4)))
        for index in 0..<count {
            let arch = 8 + index * MemoryLayout<fat_arch>.size
            slices.append(Int(UInt32(bigEndian: read(fat_arch.self, at: arch).offset)))
        }
    } else {
        slices = [0]
    }
    var names: [String] = []
    for start in slices {
        let header = read(mach_header_64.self, at: start)
        guard header.magic == MH_MAGIC_64 else { continue }
        var offset = start + MemoryLayout<mach_header_64>.size
        for _ in 0..<header.ncmds {
            let command = read(load_command.self, at: offset)
            if [UInt32(LC_LOAD_DYLIB), UInt32(LC_LOAD_WEAK_DYLIB), UInt32(LC_REEXPORT_DYLIB)].contains(command.cmd) {
                let dylib = read(dylib_command.self, at: offset)
                let nameStart = offset + Int(dylib.dylib.name.offset)
                let nameEnd = offset + Int(command.cmdsize)
                let bytes = data[nameStart..<nameEnd].prefix { $0 != 0 }
                names.append(String(decoding: bytes, as: UTF8.self))
            }
            offset += Int(command.cmdsize)
        }
    }
    return names
}

@Test func theAppBinaryLinksNeitherStoreKitNorAuthenticationServices() throws {
    let executable = try #require(Bundle.main.executableURL)
    var linked = try linkedLibraries(of: executable)
    // A debug build's executable is a stub; the app's code and links are in
    // the dylib beside it.
    let debugDylib = executable.deletingLastPathComponent().appending(path: executable.lastPathComponent + ".debug.dylib")
    if FileManager.default.fileExists(atPath: debugDylib.path) { linked += try linkedLibraries(of: debugDylib) }
    #expect(linked.contains { $0.contains("/Foundation.framework/") })
    #expect(!linked.contains { $0.contains("/StoreKit.framework/") }, "\(linked)")
    #expect(!linked.contains { $0.contains("/AuthenticationServices.framework/") }, "\(linked)")
    // The frameworks that carry them do link them.
    let frameworks = try #require(Bundle.main.privateFrameworksURL)
    let purchases = try #require(Bundle(url: frameworks.appending(path: "InfluxPurchases.framework"))?.executableURL)
    #expect(try linkedLibraries(of: purchases).contains { $0.contains("/StoreKit.framework/") })
}
