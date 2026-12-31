import Foundation

enum CogFormatProbe {
    struct Format: Equatable {
        let sampleRate: Double
        let bitDepth: Int?
    }

    private static let timeout: TimeInterval = 0.8

    static func fetch(completion: @escaping (Format?) -> Void) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.waitsForConnectivity = false

        let delegate = CogFormatProbeSessionDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let state = CogFormatProbeFetchState(completion: completion, session: session)

        let requests = [
            request(path: "/v1/now-playing/info"),
            request(path: "/v1/signal"),
        ]

        let tasks = requests.enumerated().map { index, request in
            session.dataTask(with: request) { data, response, error in
                let status = (response as? HTTPURLResponse)?.statusCode
                state.receive(index: index, data: data, statusCode: status, error: error)
            }
        }
        tasks.forEach { $0.resume() }
    }

    static func parse(info: Data, signal: Data) -> Format? {
        let decoder = JSONDecoder()
        guard
            let track = try? decoder.decode(TrackInfo.self, from: info),
            let signalPath = try? decoder.decode(SignalPath.self, from: signal)
        else {
            return nil
        }

        let status = signalPath.status
        guard status.exclusive == false, status.dop == false else {
            return nil
        }

        let source = status.sourceFormat
        guard
            track.sampleRate.isFinite,
            track.sampleRate > 0,
            source.sampleRate.isFinite,
            source.sampleRate > 0,
            source.sampleRate == track.sampleRate,
            (2 ... 64).contains(source.bitsPerChannel)
        else {
            return nil
        }

        if isDSD(track) || isDSD(source) {
            return nil
        }

        let bitDepth: Int?
        if let bits = track.bitsPerSample {
            guard (2 ... 64).contains(bits), bits == source.bitsPerChannel else { return nil }
            bitDepth = bits
        } else {
            bitDepth = nil
        }

        return Format(sampleRate: track.sampleRate, bitDepth: bitDepth)
    }

    private static func isDSD(_ track: TrackInfo) -> Bool {
        track.bitsPerSample == 1
            || mentionsDSD(track.codec)
            || mentionsDSD(track.encoding)
    }

    private static func isDSD(_ source: SignalPath.AudioFormat) -> Bool {
        source.bitsPerChannel == 1
            || mentionsDSD(source.formatID)
            || mentionsDSD(source.description)
    }

    private static func mentionsDSD(_ value: String?) -> Bool {
        guard let value = value?.lowercased() else { return false }
        return value.contains("dsd") || value.contains("dop")
    }

    private static func request(path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:7391\(path)")!)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    private struct TrackInfo: Decodable {
        let sampleRate: Double
        let bitsPerSample: Int?
        let codec: String?
        let encoding: String?

        private enum CodingKeys: String, CodingKey {
            case sampleRate = "sample_rate"
            case bitsPerSample = "bits_per_sample"
            case codec
            case encoding
        }
    }

    private struct SignalPath: Decodable {
        let status: Status

        struct Status: Decodable {
            let exclusive: Bool
            let dop: Bool
            let sourceFormat: AudioFormat
        }

        struct AudioFormat: Decodable {
            let sampleRate: Double
            let bitsPerChannel: Int
            let formatID: String?
            let description: String?

            private enum CodingKeys: String, CodingKey {
                case sampleRate = "sample_rate"
                case bitsPerChannel = "bits_per_channel"
                case formatID = "format_id"
                case description
            }
        }
    }
}

private final class CogFormatProbeSessionDelegate: NSObject, URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        willCacheResponse proposedResponse: CachedURLResponse,
        completionHandler: @escaping (CachedURLResponse?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class CogFormatProbeFetchState {
    private let queue = DispatchQueue(label: "CogFormatProbe.fetch")
    private let completion: (CogFormatProbe.Format?) -> Void
    private let session: URLSession
    private var bodies: [Data?] = [nil, nil]
    private var finished = false

    init(completion: @escaping (CogFormatProbe.Format?) -> Void, session: URLSession) {
        self.completion = completion
        self.session = session
    }

    func receive(index: Int, data: Data?, statusCode: Int?, error: Error?) {
        let outcome: (finished: Bool, format: CogFormatProbe.Format?) = queue.sync {
            guard !finished else { return (false, nil) }

            guard error == nil, statusCode == 200, let data else {
                finished = true
                return (true, nil)
            }

            bodies[index] = data
            guard let info = bodies[0], let signal = bodies[1] else {
                return (false, nil)
            }

            finished = true
            return (true, CogFormatProbe.parse(info: info, signal: signal))
        }

        guard outcome.finished else { return }
        session.invalidateAndCancel()
        completion(outcome.format)
    }
}
