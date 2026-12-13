//
//  CloudflareImageDataLoader.swift
//  Aidoku
//

import Foundation
import Nuke

final class CloudflareImageDataLoader: DataLoading, @unchecked Sendable {
    // Dedicated session with urlCache = nil avoids double disk caching alongside Nuke's DataCache
    // while still sharing HTTPCookieStorage.shared for Cloudflare clearance cookies.
    private static let imageSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        let task = Task {
            do {
                let (data, response) = try await CloudflareHandler.shared.perform(
                    request: request,
                    session: Self.imageSession
                )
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
