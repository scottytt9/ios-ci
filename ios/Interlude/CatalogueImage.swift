import ImageIO
import Network
import SwiftUI

enum ArtworkResult: @unchecked Sendable {
    case image(CGImage)
    /// A smaller rendition shown until another attempt can upgrade it.
    case fallback(CGImage)
    /// The image doesn't exist or can't be decoded.
    case unavailable
    /// The network failed after retries. Trying again later may work.
    case failed
}

extension ArtworkResult {
    var frame: CGImage? {
        switch self {
        case .image(let frame), .fallback(let frame): return frame
        case .unavailable, .failed: return nil
        }
    }
}

/// Counts the times the device regains a connection, so artwork that failed offline loads again.
final class ArtworkNetwork: ObservableObject {
    static let shared = ArtworkNetwork()
    @Published private(set) var generation = 0
    private let monitor = NWPathMonitor()
    private var online = true

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = path.status == .satisfied
            if satisfied, !self.online { self.generation += 1 }
            self.online = satisfied
        }
        monitor.start(queue: .main)
    }
}

actor ArtworkCache {
    static let shared = ArtworkCache()

    func rawImage(address: String, maxPixels: Int = 512) async -> CGImage? {
        guard let request = ArtworkRequest(address, size: CGSize(width: maxPixels, height: maxPixels), scale: 1) else { return nil }
        return await load(request).frame
    }

    private struct Pending {
        let generation = UUID()
        let request: ArtworkRequest
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<ArtworkResult, Never>]
    }

    private final class CachedArtwork {
        let frame: CGImage
        let expires: Date?

        init(_ frame: CGImage, expires: Date? = nil) {
            self.frame = frame
            self.expires = expires
        }
    }
    private let cache: NSCache<NSString, CachedArtwork> = {
        let cache = NSCache<NSString, CachedArtwork>()
        cache.totalCostLimit = 40 * 1024 * 1024
        return cache
    }()
    private let missing: NSCache<NSURL, NSDate> = {
        let cache = NSCache<NSURL, NSDate>()
        cache.countLimit = 400
        return cache
    }()
    private let transfer: CatalogueTransfer = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("catalogue-artwork", isDirectory: true)
        configuration.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 150 * 1024 * 1024, directory: directory)
        return CatalogueTransfer(configuration: configuration) { ArtworkRequest.allowed($0.absoluteString) != nil }
    }()
    private var pending: [String: Pending] = [:]
    private var queue: [String] = []
    private var active = 0
    private let parallelism = 4

    func load(_ request: ArtworkRequest) async -> ArtworkResult {
        let key = request.cacheKey as String
        if let cached = cache.object(forKey: request.cacheKey) {
            guard let expires = cached.expires else { return .image(cached.frame) }
            if expires > Date() { return .fallback(cached.frame) }
            cache.removeObject(forKey: request.cacheKey)
        }
        if let expires = missing.object(forKey: request.fetchURL as NSURL), expires.timeIntervalSinceNow > 0 { return .unavailable }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .failed); return }
                if pending[key] != nil {
                    pending[key]?.waiters[waiter] = continuation
                } else {
                    pending[key] = Pending(request: request, waiters: [waiter: continuation])
                    queue.append(key)
                    pump()
                }
            }
        } onCancel: {
            Task { await self.cancel(key, waiter: waiter) }
        }
    }

    private func pump() {
        while active < parallelism, !queue.isEmpty {
            let key = queue.removeFirst()
            guard let job = pending[key], job.task == nil else { continue }
            active += 1
            let request = job.request
            let generation = job.generation
            let transfer = self.transfer
            pending[key]?.task = Task.detached(priority: .utility) {
                let result = await Self.decode(request, using: transfer)
                await self.complete(key, generation: generation, result: result)
            }
        }
    }

    private func cancel(_ key: String, waiter: UUID) {
        guard let continuation = pending[key]?.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: .failed)
        if pending[key]?.waiters.isEmpty == true {
            pending.removeValue(forKey: key)?.task?.cancel()
            queue.removeAll { $0 == key }
        }
    }

    private func complete(_ key: String, generation: UUID, result: ArtworkResult) {
        active -= 1
        defer { pump() }
        guard pending[key]?.generation == generation, let job = pending.removeValue(forKey: key) else { return }
        let request = job.request
        switch result {
        case .image(let frame):
            cache.setObject(CachedArtwork(frame), forKey: request.cacheKey, cost: frame.bytesPerRow * frame.height)
        case .fallback(let frame):
            // Share the preview during scrolling and allow the next scheduled attempt to upgrade it.
            cache.setObject(CachedArtwork(frame, expires: Date().addingTimeInterval(8)),
                forKey: request.cacheKey, cost: frame.bytesPerRow * frame.height)
        case .unavailable: missing.setObject(Date().addingTimeInterval(10 * 60) as NSDate, forKey: request.fetchURL as NSURL)
        case .failed: break
        }
        for waiter in job.waiters.values { waiter.resume(returning: result) }
    }

    /// Try a smaller rendition before allowing visible artwork to sit empty.
    private static func decode(_ request: ArtworkRequest, using transfer: CatalogueTransfer) async -> ArtworkResult {
        let result = await fetch(request.fetchURL, maxPixels: request.maxPixels, using: transfer)
        guard result.frame == nil, !Task.isCancelled, let smaller = request.smallerURL else { return result }
        if case .image(let frame) = await fetch(smaller, maxPixels: request.maxPixels, using: transfer) { return .fallback(frame) }
        return result
    }

    private static func fetch(_ url: URL, maxPixels: Int, using transfer: CatalogueTransfer) async -> ArtworkResult {
        do {
            let (data, response) = try await transfer.data(for: URLRequest(url: url), limit: 5 * 1024 * 1024)
            let status = response.statusCode
            if status == 200 {
                guard let frame = thumbnail(data, maxPixels: maxPixels) else { return .unavailable }
                return .image(frame)
            }
            if (400..<500).contains(status), status != 408, status != 429 { return .unavailable }
        } catch CatalogueTransfer.Failure.tooLarge {
            return .unavailable
        } catch {}
        return .failed
    }

    private static func thumbnail(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 16_000_000 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
    }
}

/// Restarts artwork loading when the size, address or connection changes.
private struct ArtworkAttempt: Hashable {
    let request: ArtworkRequest?
    let network: Int
}

struct CatalogueImage: View {
    let address: String?
    var cornerRadius: CGFloat = 9
    @Environment(\.displayScale) private var scale
    @ObservedObject private var network = ArtworkNetwork.shared
    @State private var artwork: (ArtworkRequest, CGImage)?
    @State private var unavailable: ArtworkRequest?
    /// The frame on screen is a smaller rendition shown after the full size failed.
    @State private var fallbackShown = false

    /// Pauses between rounds after a failed load while the view stays on screen.
    private static let laterRetries: [Duration] = [.seconds(10), .seconds(30)]

    init(_ address: String?, cornerRadius: CGFloat = 9) {
        self.address = address
        self.cornerRadius = cornerRadius
    }

    var body: some View {
        GeometryReader { area in
            let request = ArtworkRequest(address, size: area.size, scale: scale)
            Group {
                // A resized view keeps showing the previous frame while the new size loads.
                if let (loaded, frame) = artwork, loaded.url == request?.url {
                    Image(decorative: frame, scale: scale).resizable().scaledToFill()
                        .transition(.opacity.animation(.easeOut(duration: 0.22)))
                } else if ArtworkRequest.allowed(address) == nil || (request != nil && unavailable == request) {
                    ArtworkPlaceholder(cornerRadius: cornerRadius)
                } else {
                    ShimmerBox(cornerRadius: cornerRadius)
                }
            }
            .frame(width: area.size.width, height: area.size.height)
            .clipped()
            .task(id: ArtworkAttempt(request: request, network: network.generation)) {
                guard let request else { return }
                if let (loaded, _) = artwork, loaded == request, !fallbackShown { return }
                for round in 0...Self.laterRetries.count {
                    if round > 0 {
                        do { try await Task.sleep(for: Self.laterRetries[round - 1]) } catch { return }
                    }
                    let result = await ArtworkCache.shared.load(request)
                    guard !Task.isCancelled else { return }
                    switch result {
                    case .image(let frame):
                        artwork = (request, frame)
                        unavailable = nil
                        fallbackShown = false
                        return
                    case .fallback(let frame):
                        // Shows the smaller image now and tries the full size again in the next round.
                        artwork = (request, frame)
                        unavailable = nil
                        fallbackShown = true
                    case .unavailable:
                        if artwork?.0.url != request.url { unavailable = request }
                        return
                    case .failed:
                        if artwork?.0.url != request.url { unavailable = request }
                    }
                }
            }
        }
        .clipShape(.rect(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
    }
}

/// Shown in place of artwork that doesn't exist or can't be reached.
struct ArtworkPlaceholder: View {
    var cornerRadius: CGFloat = 9

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(Color.primary.opacity(0.08))
            .overlay {
                Image(systemName: "film")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
            }
    }
}

struct StudioLogoView: View {
    let address: String?
    let fallback: String
    var maxHeight: CGFloat = 78
    @Environment(\.displayScale) private var scale
    @State private var logoImage: CGImage?
    @State private var loadedAddress: String?

    var body: some View {
        Group {
            if let logoImage, loadedAddress == address {
                Image(logoImage, scale: scale, label: Text(fallback))
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 260, maxHeight: maxHeight, alignment: .leading)
                    .shadow(color: .black.opacity(0.65), radius: 10, y: 4)
                    .transition(.opacity.animation(.easeOut(duration: 0.22)))
                    .accessibilityAddTraits(.isHeader)
            } else {
                Text(fallback)
                    .font(.largeTitle.bold())
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .task(id: address) {
            guard let address, !address.isEmpty else { logoImage = nil; loadedAddress = nil; return }
            if let frame = await ArtworkCache.shared.rawImage(address: address, maxPixels: 640), !Task.isCancelled {
                logoImage = frame
                loadedAddress = address
            }
        }
    }
}

struct ShimmerBox: View {
    var cornerRadius: CGFloat = 9
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -0.7

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(Color.primary.opacity(0.08))
            .overlay {
                if !reduceMotion {
                    GeometryReader { geo in
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.14), .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(width: geo.size.width * 1.4)
                        .offset(x: phase * geo.size.width)
                    }
                    .clipped()
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.35).repeatCount(2, autoreverses: false)) {
                    phase = 1.4
                }
            }
    }
}

struct CinemaPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.15), value: configuration.isPressed)
    }
}

extension ProfileTheme {
    static func readableAccent(_ hex: String) -> Color {
        if luminance(hex) >= 0.28 { return color(hex) }
        let raw = channels(hex)
        return Color(red: min(1, (raw[0] + 2) / 3), green: min(1, (raw[1] + 2) / 3), blue: min(1, (raw[2] + 2) / 3))
    }
}
