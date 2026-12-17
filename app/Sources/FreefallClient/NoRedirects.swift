import Foundation

/// Requests that carry a key to a server the user set up do not follow a
/// redirect: the key and the text belong to that server, not to wherever it
/// points. The 3xx answer is then reported like any other error status.
public final class NoRedirects: NSObject, URLSessionTaskDelegate {
    public static let shared = NoRedirects()

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
