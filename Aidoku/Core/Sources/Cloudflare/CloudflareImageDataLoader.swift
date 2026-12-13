//
//  CloudflareImageDataLoader.swift
//  Aidoku
//

import Foundation
import Nuke

final class CloudflareImageDataLoader: DataLoading, @unchecked Sendable {
    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        let task = Task {
            do {
                let (data, response) = try await CloudflareHandler.shared.perform(request: request)
                didReceiveData(data, response)
                completion(nil)
            } catch {
                completion(error)
            }
        }
        return CancellableTask(task: task)
    }
}

private struct CancellableTask: Cancellable {
    let task: Task<Void, Never>
    func cancel() { task.cancel() }
}
