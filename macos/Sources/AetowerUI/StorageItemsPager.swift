import AetowerBridge
import Foundation
import Observation

/// One Storage Explorer page and the request driving its sort indicators.
@MainActor
@Observable
final class StorageItemsPager {
    struct Request: Equatable, Sendable {
        let reportStamp: UInt64?
        let roots: [String]
        let offset: UInt32
        let limit: UInt32
        let sortKey: String
        let sortDescending: Bool

        init(reportStamp: UInt64?, roots: [String], offset: Int, limit: Int,
             sortKey: String, sortDescending: Bool) {
            self.reportStamp = reportStamp
            self.roots = roots
            self.offset = UInt32(clamping: offset)
            self.limit = UInt32(clamping: max(1, limit))
            self.sortKey = sortKey
            self.sortDescending = sortDescending
        }
    }

    typealias Reader = @MainActor (Request) async throws -> StorageHygieneItemsPageModel

    private enum Phase: Equatable {
        case idle
        case loading(UUID)
        case ready
        case failed(String)
    }

    private let reader: Reader
    private let task: AppStateTask
    private var phase = Phase.idle
    private(set) var request: Request?
    private(set) var page: StorageHygieneItemsPageModel?

    var isLoading: Bool {
        if case .loading = phase { return true }
        return false
    }

    var errorMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    init(task: AppStateTask = AppStateTask(), reader: @escaping Reader) {
        self.task = task
        self.reader = reader
    }

    convenience init(bridge: EngineBridge) {
        let queue = BridgeReadQueue("storage-items-page")
        self.init { request in
            guard let result = await queue.read({
                let response = bridge.storageHygieneItemsPageJSON(
                    roots: request.roots,
                    maxDepth: 5,
                    offset: request.offset,
                    limit: request.limit,
                    mode: "instant_cached",
                    sortKey: request.sortKey,
                    sortDescending: request.sortDescending
                )
                return Result { try Self.decode(response) }
            }) else { throw CancellationError() }
            return try result.get()
        }
    }

    func matches(reportStamp: UInt64?, roots: [String]) -> Bool {
        request?.reportStamp == reportStamp && request?.roots == roots
    }

    func load(_ request: Request, force: Bool = false) {
        if !force, self.request == request, isLoading || phase == .ready { return }

        // Invalidate the previous run before fetch replaces its task. Even
        // identical forced requests can complete in a different order.
        let run = UUID()
        phase = .loading(run)
        if !matches(reportStamp: request.reportStamp, roots: request.roots) {
            page = nil
        }
        self.request = request
        task.fetch(owner: self, operation: { [reader] in
            try await reader(request)
        }) { pager, result in
            guard pager.phase == .loading(run) else { return }
            switch result {
            case .success(let page):
                pager.page = page
                pager.phase = .ready
            case .failure(let error):
                // Keep the last usable page from this report available for retry.
                pager.phase = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        phase = .idle
        task.cancel()
    }

    private struct ReadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    nonisolated static func decode(_ response: JsonQueryResult) throws -> StorageHygieneItemsPageModel {
        guard let json = response.json, response.errorMessage == nil else {
            throw ReadError(message: response.errorMessage ?? "Storage items page returned no payload.")
        }
        do {
            return try AetowerJSON.snakeCaseDecoder().decode(StorageHygieneItemsPageModel.self, from: Data(json.utf8))
        } catch {
            throw ReadError(message: "Storage items page decode failed: \(error.localizedDescription)")
        }
    }
}
