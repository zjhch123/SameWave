import CTranslate2Bridge
import Dispatch
import Foundation

enum OpusMTError: LocalizedError {
    case initializationFailed(String)
    case translationFailed(String)

    var errorDescription: String? {
        switch self {
        case .initializationFailed(let detail):
            String(localized: "Could not initialize Opus-MT translator: \(detail)")
        case .translationFailed(let detail):
            String(localized: "Opus-MT draft translation failed: \(detail)")
        }
    }
}

protocol DraftTranslatorProtocol: Sendable {
    func translate(_ text: String) async throws -> String
}

private final class OwnedCT2Handle {
    let pointer: UnsafeMutableRawPointer
    init(pointer: UnsafeMutableRawPointer) { self.pointer = pointer }
    deinit { ct2_translator_free(pointer) }
}

/// Fast CPU INT8 Opus-MT en-zh draft translator backed by `CTranslate2Bridge.xcframework`.
actor OpusMTTranslator: DraftTranslatorProtocol {
    nonisolated let unownedExecutor: UnownedSerialExecutor
    private let queue: DispatchSerialQueue
    private let handle: OwnedCT2Handle

    init(
        modelDirectoryURL: URL,
        targetToken: String = ">>cmn_Hans<<",
        beamSize: Int = 1,
        numThreads: Int = 2,
        powerSaving: Bool = false
    ) throws {
        let queue = DispatchSerialQueue(
            label: "com.plus.samewave.opusmt",
            qos: powerSaving ? .background : .utility
        )
        self.queue = queue
        self.unownedExecutor = queue.asUnownedSerialExecutor()

        var errorPtr: UnsafeMutablePointer<CChar>?
        let rawHandle = modelDirectoryURL.path.withCString { dirCStr in
            targetToken.withCString { tokCStr in
                ct2_translator_create(
                    dirCStr,
                    tokCStr,
                    Int32(max(1, beamSize)),
                    Int32(max(1, numThreads)),
                    &errorPtr
                )
            }
        }
        defer {
            if let errorPtr { ct2_string_free(errorPtr) }
        }
        guard let rawHandle else {
            let detail = errorPtr.map { String(cString: $0) } ?? "Unknown CTranslate2 error"
            throw OpusMTError.initializationFailed(detail)
        }
        self.handle = OwnedCT2Handle(pointer: rawHandle)
    }

    func translate(_ text: String) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return TranscriptText.singleLine(try Self.translateSync(handle: handle.pointer, text: trimmed))
    }

    private static func translateSync(handle: UnsafeMutableRawPointer, text: String) throws -> String {
        var outputPtr: UnsafeMutablePointer<CChar>?
        var errorPtr: UnsafeMutablePointer<CChar>?
        let rc = text.withCString { textCStr in
            ct2_translator_translate(handle, textCStr, &outputPtr, &errorPtr)
        }
        defer {
            if let outputPtr { ct2_string_free(outputPtr) }
            if let errorPtr { ct2_string_free(errorPtr) }
        }
        guard rc == 0 else {
            let detail = errorPtr.map { String(cString: $0) } ?? "CTranslate2 status \(rc)"
            throw OpusMTError.translationFailed(detail)
        }
        return outputPtr.map { String(cString: $0) } ?? ""
    }
}
