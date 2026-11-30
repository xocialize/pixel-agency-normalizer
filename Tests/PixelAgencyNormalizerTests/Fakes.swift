import CoreGraphics
import Foundation
import ImageIO
import MESCore
@testable import PixelAgencyNormalizer
import Synchronization
import UniformTypeIdentifiers

/// Models without MLX: the catalog a Pixel Agency engine would host, answering like real packages do (sizes a little off,
/// alpha dropped, mattes at their own resolution), so the normalizer's rules are what make the outputs right.
final class FakeHost: ModelHost {
    let cards: [ModelCard]
    let calls = Mutex<[ModelWork]>([])
    let prepared = Mutex<[String]>([])
    let resident = Mutex<Set<String>>([])
    /// A failure every run throws, when set.
    let failure: (any Error & Sendable)?
    /// Layers a decomposer returns beyond the count it was asked for (a model that misses the count).
    let extraLayers: Int
    /// Edit models that hand their first image back as it is (a model that paints nothing).
    let echoEdits: Set<String>
    /// The score a segmenter gives a box prompt (a real one scores a miss near zero and may still return pixels).
    let boxScore: Float
    /// Routes a capability's helper to a model that isn't default-routable when no other serves it (a host whose only
    /// inpainter is under restricted terms).
    let routesRestricted: Bool

    init(_ cards: [ModelCard] = FakeHost.catalog, failure: (any Error & Sendable)? = nil, extraLayers: Int = 0,
         echoEdits: Set<String> = [], boxScore: Float = 0.9, routesRestricted: Bool = false) {
        self.cards = cards; self.failure = failure; self.extraLayers = extraLayers; self.echoEdits = echoEdits
        self.boxScore = boxScore; self.routesRestricted = routesRestricted
    }

    func models() async -> [ModelCard] { cards }

    func route(_ capability: ModelCapability, model: String?) async throws -> ModelRoute {
        let card = model.map { id in cards.first { $0.id == id && $0.capabilities.contains(capability) } }
            ?? cards.first { $0.capabilities.contains(capability) && $0.isDefaultRoutable }
            ?? (routesRestricted ? cards.first { $0.capabilities.contains(capability) } : nil)
        guard let card else { throw MESError(.modelUnavailable, "No model \(model ?? "(default)") for \(capability).") }
        return ModelRoute(id: card.id, packageID: "fake." + card.id, capability: capability, displayName: card.displayName,
                          license: card.license, envelope: card.envelope, defaults: card.defaults, revision: card.revision,
                          footprintBytes: card.footprintBytes, requestKeys: card.requestKeys)
    }

    func prepare(_ route: ModelRoute, progress: @escaping @Sendable (ModelProgress) -> Void) async throws {
        progress(ModelProgress(phase: "loading", fraction: 0.5))
        prepared.withLock { $0.append(route.id) }
        resident.withLock { _ = $0.insert(route.packageID) }
    }

    func run(_ work: ModelWork, progress: @escaping @Sendable (ModelProgress) -> Void) async throws -> ModelResult {
        calls.withLock { $0.append(work) }
        if let failure { throw failure }
        progress(ModelProgress(phase: "denoise", fraction: 1, step: 1, totalSteps: 1))
        let first = work.inputs["image"]?.first ?? work.inputs["images"]?.first
        let (w, h) = first.flatMap(Self.size) ?? (64, 64)
        switch work.route.capability {
        case .textToImage:
            let shade = CGFloat(work.seed % 251) / 255
            return .image(Self.solid(work.width ?? 1024, work.height ?? 1024, red: shade, green: 0.5, blue: 1 - shade))
        case .imageEdit where echoEdits.contains(work.route.id):
            return .image(first!)
        case .imageEdit:
            return .image(Self.solid(max(16, w / 2), max(16, h / 2), red: 0.2, green: 0.8, blue: 0.2))   // its own size
        case .imageInpaint:
            return .image(Self.solid(w, h, red: 1, green: 0, blue: 1))
        case .imageUpscale:
            let scale = work.params["scale"]?.intValue ?? 4
            return .image(Self.solid(w * scale - 2, h * scale - 2, red: 0.5, green: 0.5, blue: 0.5))   // off by a little
        case .imageRestore, .imageRelight, .imageColorize:
            return .image(Self.solid(w, h, red: 0.3, green: 0.3, blue: 0.3))
        case .matting:
            // What stands out from the picture's corner colour, at its own (half) resolution: on a plain background, the
            // things in front of it, all of them.
            guard let first, let matte = Self.standingOut(first) else { return .matte(Self.greyMatte(max(8, w / 2), max(8, h / 2)), score: 0.9) }
            return .matte(matte, score: 0.9)
        case .promptSegment:
            // A box prompt selects the box; point prompts select what is nearer an include point than any exclude point.
            if let box = work.params["box"]?.arrayValue?.compactMap(\.numberValue), box.count == 4 {
                return .matte(Self.region(w, h) { x, y in x >= box[0] && x < box[2] && y >= box[1] && y < box[3] }, score: boxScore)
            }
            if let points = work.params["points"]?.arrayValue?.map({ $0.arrayValue?.compactMap(\.numberValue) ?? [] }), !points.isEmpty,
               let labels = work.params["pointLabels"]?.arrayValue?.compactMap(\.intValue), labels.count == points.count, labels.contains(0) {
                return .matte(Self.region(w, h) { x, y in
                    let nearest = points.indices.min { a, b in
                        hypot(points[a][0] - x, points[a][1] - y) < hypot(points[b][0] - x, points[b][1] - y)
                    }!
                    return labels[nearest] == 1
                }, score: 0.8)
            }
            return .matte(Self.greyMatte(max(8, w / 2), max(8, h / 2)), score: 0.9)
        case .defectDetect:
            return .matte(Self.greyMatte(max(8, w / 2), max(8, h / 2)), score: 0.9)
        case .imageAnalysis where work.params["prompt"]?.stringValue?.contains("red box") == true:
            return .text("A red mug.\nIt sits on the table.")
        case .imageAnalysis:
            return .text(#"Sure! {"caption": "A test card.", "alt_text": "A test card.", "tags": ["Test", "Card"]}"#)
        case .imageQualityScore:
            return .score(1.4, subscores: [:])
        case .layerDecompose:
            // At its working size (half the input's), every layer shown everywhere it covers, as Ming does.
            let n = (work.params["layerCount"]?.intValue ?? 3) + extraLayers
            let (lw, lh) = (max(8, w / 2), max(8, h / 2))
            let layers = (0..<n).map { Self.band($0, of: n, width: lw, height: lh) }
            let card = cards.first { $0.id == work.route.id }
            return .layers(layers, composite: card?.producesComposite == true ? Self.solid(lw, lh, red: 0.4, green: 0.4, blue: 0.4) : nil)
        default:
            throw MESError(.modelUnavailable, "The fake doesn't run \(work.route.capability).")
        }
    }

    func residentPackages() async -> Set<String> { resident.withLock { $0 } }
    func evict(packageID: String) async { resident.withLock { _ = $0.remove(packageID) } }
    func footprints() async -> [String: UInt64] {
        Dictionary(uniqueKeysWithValues: cards.map { ("fake." + $0.id, $0.footprintBytes ?? 0) })
    }
    func modelID(forPackage packageID: String) async -> String? {
        packageID.hasPrefix("fake.") ? String(packageID.dropFirst(5)) : nil
    }

    static let apache = ModelCard.License(.permissive, weights: ["Apache-2.0"])
    static let research = ModelCard.License(.restricted, weights: ["LicenseRef-Qwen-Research"])

    static func model(_ id: String, _ capabilities: [ModelCapability], license: ModelCard.License = apache,
                      maturity: ModelCard.Maturity = .prod, guidance: Double? = nil, maxPixels: Int = 2_100_000,
                      maxInputs: Int = 1, gb: Double = 2) -> ModelCard {
        ModelCard(id: id, displayName: id.capitalized, capabilities: capabilities, maturity: maturity, license: license,
                  sourceRepo: "example/\(id)", revision: String(repeating: "ab", count: 20),
                  envelope: .init(maxPixels: maxPixels, multipleOf: 16, maxInputs: maxInputs),
                  defaults: .init(steps: 4, guidance: guidance), footprintBytes: UInt64(gb * 1_073_741_824), downloaded: true)
    }

    /// A decomposer: Ming-Image Design-Layer's limits (12 layers, a composite).
    static func decomposer(_ id: String = "ming-image-layer", maxLayers: Int = 12, composite: Bool = true) -> ModelCard {
        var card = model(id, [.layerDecompose], gb: 8)
        card.maxLayerCount = maxLayers
        card.producesComposite = composite
        return card
    }

    /// An edit model trained to repaint a masked region (`ModelCard.maskedEdit`): Bria Fibo 2.0's shape.
    static func maskedEditor(_ id: String = "fibo-2-dev") -> ModelCard {
        var card = model(id, [.textToImage, .imageEdit], guidance: 1, gb: 10)
        card.maskedEdit = true
        return card
    }

    /// Without a decomposer: Pixel Agency's own engines (pixel-agency-image-engine, Desktop's built-in) host none.
    static var catalogWithoutDecomposer: [ModelCard] { catalog.filter { !$0.capabilities.contains(.layerDecompose) } }

    static let catalog: [ModelCard] = [
        model("z-image-turbo", [.textToImage], guidance: 1, gb: 12),
        model("klein-4b", [.textToImage, .imageEdit], guidance: 4, maxInputs: 4, gb: 8),
        model("qwen-image-2.1", [.textToImage], license: research, guidance: 1, gb: 30),
        model("mage-flow-edit-turbo", [.imageEdit], guidance: 1, maxPixels: 1024 * 1024, maxInputs: 3, gb: 14),
        model("lama-inpaint", [.imageInpaint]),
        model("realplksr-upscale", [.imageUpscale]),
        model("nerve-upscale", [.imageUpscale]),
        model("heart-upscale", [.imageUpscale]),
        model("nafnet-restore", [.imageRestore]),
        model("defect-detect", [.defectDetect]),
        model("cidnet-relight", [.imageRelight]),
        model("ddcolor-colorize", [.imageColorize]),
        model("birefnet-matte", [.matting]),
        model("sam21-segment", [.promptSegment]),
        model("mage-vl", [.imageAnalysis]),
        model("siglip2-quality", [.imageQualityScore]),
        model("tiny-llm", [.llm]),
        decomposer(),
    ]

    static func size(_ image: ModelImage) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(image.data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return (cg.width, cg.height)
    }

    static func solid(_ w: Int, _ h: Int, red: CGFloat, green: CGFloat, blue: CGFloat) -> ModelImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ModelImage(format: .png, data: png(ctx.makeImage()!), width: w, height: h)
    }

    /// Layer `i` of `n`: a vertical band of colour, clear elsewhere; the last layer is an opaque background.
    static func band(_ i: Int, of n: Int, width w: Int, height h: Int) -> ModelImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: CGFloat(i) / CGFloat(max(1, n - 1)), green: 0.3, blue: 0.6, alpha: 1)
        if i == n - 1 {
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        } else {
            ctx.fill(CGRect(x: i * w / max(1, n - 1), y: 0, width: max(1, w / max(1, n - 1)), height: h))
        }
        return ModelImage(format: .png, data: png(ctx.makeImage()!), width: w, height: h)
    }

    /// A full-size binary matte: white where `inside` says so, in the picture's pixel coordinates (top-left origin).
    static func region(_ w: Int, _ h: Int, _ inside: (Double, Double) -> Bool) -> ModelMatte {
        var values = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w where inside(Double(x) + 0.5, Double(y) + 0.5) { values[y * w + x] = 255 } }
        return matte(values, w, h)
    }

    /// A matte, at half the picture's size, of the pixels that differ from its top-left pixel.
    static func standingOut(_ image: ModelImage) -> ModelMatte? {
        guard let source = CGImageSourceCreateWithData(image.data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let (w, h) = (max(8, cg.width / 2), max(8, cg.height / 2))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let values = (0..<(w * h)).map { i -> UInt8 in
            let d = (0..<3).reduce(0) { $0 + abs(Int(rgba[i * 4 + $1]) - Int(rgba[$1])) }
            return d > 60 ? 255 : 0
        }
        return matte(values, w, h)
    }

    static func matte(_ values: [UInt8], _ w: Int, _ h: Int) -> ModelMatte {
        var copy = values
        let image = copy.withUnsafeMutableBytes { buffer -> CGImage in
            CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue)!.makeImage()!
        }
        return ModelMatte(data: png(image), width: w, height: h)
    }

    static func greyMatte(_ w: Int, _ h: Int) -> ModelMatte {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: w / 4, y: h / 4, width: w / 2, height: h / 2))
        return ModelMatte(data: png(ctx.makeImage()!), width: w, height: h)
    }

    static func png(_ image: CGImage) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }
}

/// One prose profile, for Z-Image Turbo, on the fake host's `tiny-llm`: it rewrites every prompt it's given.
final class FakeEnhancer: PromptEnhancing {
    static let rewrite = "A white lighthouse stands on a rocky headland at dusk, its lamp just lit against a violet sky."
    let calls = Mutex<[String]>([])

    var backboneIDs: [String] { ["tiny-llm"] }
    var profiles: [PromptProfile] {
        [PromptProfile(id: "z-image", version: 2, title: "Z-Image", models: ["z-image-turbo"], policy: .recommended,
                       backbone: "tiny-llm")]
    }
    func profile(forModel model: String) -> PromptProfile? { profiles.first { $0.models.contains(model) } }

    func skip(_ prompt: String, profile: PromptProfile, task: PromptTask, always: Bool) -> PromptOutcome? {
        task.needsVision ? .needsVision : nil
    }

    func enhance(_ prompt: String, profile: PromptProfile, task: PromptTask, always: Bool,
                 targetSize: (width: Int, height: Int)?, seed: UInt64, timeout: Duration,
                 backbone: ModelRoute) async throws -> PromptRewrite {
        calls.withLock { $0.append(backbone.id) }
        return PromptRewrite(prompt: Self.rewrite, outcome: .enhanced)
    }
}

/// Profiles on the fake host's `tiny-llm`: Fibo 2.0's, which rewrites an edit's instruction from its words alone
/// (AB-A-0303), Klein 4B's, whose edit rewriter would need to see the image, and Mage's, which has no edit rewrite.
final class EditEnhancer: PromptEnhancing {
    static let rewrite = #"{"edit_instruction": "Make the lighthouse green."}"#
    let calls = Mutex<[PromptTask]>([])
    let asked = Mutex<[String]>([])

    var backboneIDs: [String] { ["tiny-llm"] }
    var profiles: [PromptProfile] {
        [PromptProfile(id: "fibo2", version: 1, title: "Fibo 2.0", models: ["fibo-2-dev"], policy: .recommended, structured: true,
                       backbone: "tiny-llm"),
         PromptProfile(id: "klein", version: 1, title: "Klein", models: ["klein-4b"], policy: .recommended, backbone: "tiny-llm"),
         PromptProfile(id: "mage", version: 1, title: "Mage", models: ["mage-flow-edit-turbo"], policy: .recommended, backbone: "tiny-llm")]
    }
    func profile(forModel model: String) -> PromptProfile? { profiles.first { $0.models.contains(model) } }

    func skip(_ prompt: String, profile: PromptProfile, task: PromptTask, always: Bool) -> PromptOutcome? {
        if task == .imageEdit { asked.withLock { $0.append(profile.id) } }
        // Mage's profile has no edit rewrite at all, as the kit answers for a profile without that instruction.
        if task == .imageEdit, profile.id == "mage" { return .noInstruction }
        return task.needsVision && profile.id != "fibo2" ? .needsVision : nil
    }

    func enhance(_ prompt: String, profile: PromptProfile, task: PromptTask, always: Bool,
                 targetSize: (width: Int, height: Int)?, seed: UInt64, timeout: Duration,
                 backbone: ModelRoute) async throws -> PromptRewrite {
        calls.withLock { $0.append(task) }
        return PromptRewrite(prompt: task == .imageEdit ? Self.rewrite : FakeEnhancer.rewrite, outcome: .enhanced,
                             suggestedSize: SuggestedSize(aspectRatio: "16:9"))
    }
}
