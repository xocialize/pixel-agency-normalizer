import CoreGraphics
import Foundation
import ImageIO
@testable import MESConformance
import MESCore
import MESEngineCore
import MESEngineKit
@testable import PixelAgencyNormalizer
import Testing

// The normalizer over a host with no MLX in it: the MES conformance suite passes, and the Image profile's rules hold
// whatever the host's models return. pixel-agency-image-engine's tests run the same normalizer over mlx-image-runtime.

func config() -> EngineConfiguration {
    let spool = FileManager.default.temporaryDirectory.appendingPathComponent("pa-normalizer-\(UUID().uuidString)")
    var c = EngineConfiguration(id: "eng_normalizer_test", name: "Pixel Agency Normalizer (test)",
                                implementationName: "pixel-agency-normalizer", implementationVersion: "0.4.0", spoolDirectory: spool)
    c.advertise = false
    c.sweepInterval = .milliseconds(200)
    return c
}

/// Serves a normalizer over `host` on a free loopback port, connected with the conformance suite's probe.
func withEngine(host: FakeHost = FakeHost(), enhancer: (any PromptEnhancing)? = nil, options: ImageNormalizer.Options = .init(),
                _ body: (Probe) async throws -> Void) async throws {
    let engine = ImageNormalizer(host: host, enhancer: enhancer, options: options)
    let server = MESEngineServer(engine: engine, configuration: config())
    let (ports, continuation) = AsyncStream<Int>.makeStream()
    let app = try await server.makeApplication { port in continuation.yield(port) }
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await app.runService() }
        var it = ports.makeAsyncIterator()
        guard let port = await it.next() else { return }
        let probe = try await Probe.connect(Wire(baseURL: URL(string: "http://127.0.0.1:\(port)/mes/v0")!))
        try await body(probe)
        group.cancelAll()
    }
}

func image(_ data: Data = Fixtures.png()) -> RequestInput { .one(.inline(mediaType: "image/png", data: data)) }

/// A picture whose left half is fully transparent.
func halfClearPNG(width: Int = 64, height: Int = 48) -> Data {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red: 0.9, green: 0.5, blue: 0.1, alpha: 1)
    ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    return FakeHost.png(ctx.makeImage()!)
}

/// The IMAGE-014 to IMAGE-016 results of a conformance run.
func decomposeResults(_ report: ConformanceReport) -> [String: TestResult.Status] {
    Dictionary(uniqueKeysWithValues: report.results.filter { ["IMAGE-014", "IMAGE-015", "IMAGE-016"].contains($0.id) }
        .map { ($0.id, $0.status) })
}

@Suite("Pixel Agency Normalizer", .serialized)
struct NormalizerTests {
    @Test("Conformance: every applicable BASE and IMAGE test passes against the normalizer over an MLX-free host")
    func conformance() async throws {
        try await withEngine(enhancer: FakeEnhancer()) { probe in
            let report = await ConformanceRunner.run(probe)
            let failed = report.results.filter { $0.status == .fail }.map { "\($0.id): \($0.detail ?? "")" }
            #expect(failed.isEmpty, "\(failed.joined(separator: "\n"))")
            #expect(report.conformsToBase && report.conformsToImage == true)
            #expect(report.results.first { $0.id == "IMAGE-011" }?.status == .pass, "the prompt enhancer's preview runs")
            #expect(decomposeResults(report) == ["IMAGE-014": .pass, "IMAGE-015": .pass, "IMAGE-016": .pass],
                    "decompose runs on the decomposer, with its composite")
            // A subject on matte (RFC 0011), by a box and by points, with the segmenter beside the matting model.
            #expect(report.results.first { $0.id == "IMAGE-020" }?.status == .pass)
            #expect(report.results.first { $0.id == "IMAGE-020" }?.detail == "ran: birefnet-matte box, birefnet-matte points.")
            #expect(report.results.first { $0.id == "IMAGE-021" }?.status == .pass)
        }
    }

    @Test("matte with a subject: the segmenter gets the box in pixels or the points, the matte is kept where its mask is, and it is named as a helper")
    func matteSubject() async throws {
        let host = FakeHost()
        try await withEngine(host: host) { probe in
            let d = try #require(probe.descriptor("image.matte"))
            #expect(d.params["properties"]?["subject"]?["oneOf"]?.arrayValue?.count == 2)
            #expect(d.models.allSatisfy { $0.supports("subject") == ["box", "points"] })
            #expect(d.models.first?.notes?.contains("picks it out and the matte is kept where its mask is") == true)
            func levels(_ job: Job, _ index: Int = 0, channel: Int = 0) async throws -> (left: Double, right: Double) {
                let image = try DecodedImage(try await probe.output(job, index).1)
                return (image.mean(channel: channel, in: Fixtures.leftBallCore), image.mean(channel: channel, in: Fixtures.rightBallCore))
            }

            // Without a subject: both balls, one model run, nothing new in the result.
            let whole = try await probe.succeed(JobRequest(operation: "image.matte", inputs: ["image": image(Fixtures.twoBalls())]))
            let both = try await levels(whole)
            #expect(both.left == 255 && both.right == 255)
            #expect(whole.result?.provenance.helpers == nil && whole.result?.effective["subject"] == nil)
            #expect(host.calls.withLock { $0.map(\.route.capability) } == [.matting])

            // A box around the left ball: the matting model, then the segmenter with the box as [x0, y0, x1, y1] pixels.
            let boxed = try await probe.succeed(JobRequest(operation: "image.matte", inputs: ["image": image(Fixtures.twoBalls())],
                                                           params: ["subject": ["box": Fixtures.leftBallBox.json]]))
            let mask = try await levels(boxed), extract = try await levels(boxed, 1, channel: 3)
            #expect(mask.left == 255 && mask.right == 0 && extract.left == 255 && extract.right == 0)
            let call = try #require(host.calls.withLock { $0.last })
            #expect(call.route.id == "sam21-segment" && call.params["box"] == [16, 16, 112, 112] && call.params["points"] == nil)
            #expect(host.calls.withLock { $0.suffix(2).map(\.route.capability) } == [.matting, .promptSegment])
            #expect(ImageSubject(boxed.result?.effective["subject"]) == .box(Fixtures.leftBallBox))
            #expect(boxed.result?.effective["model_params"]?["segmenter"] == "sam21-segment")
            let helper = try #require(boxed.result?.provenance.helpers?.first)
            #expect(helper.id == "sam21-segment" && helper.role == "subject" && helper.license.commercialUse == .yes)
            #expect(boxed.result?.provenance.model.id == "birefnet-matte" && boxed.warnings.isEmpty)

            // Points: on the right ball, off the left one. The segmenter gets them in pixels with 1 and 0.
            let pointed = try await probe.succeed(JobRequest(operation: "image.matte", inputs: ["image": image(Fixtures.twoBalls())],
                params: ["subject": ["points": [["x": 0.75, "y": 0.5, "label": "include"], ["x": 0.25, "y": 0.5, "label": "exclude"]]], "outputs": ["mask"]]))
            let right = try await levels(pointed)
            #expect(right.left == 0 && right.right == 255 && pointed.result?.outputs.map(\.name) == ["mask"])
            let points = try #require(host.calls.withLock { $0.last })
            #expect(points.params["points"] == [[192, 64], [64, 64]] && points.params["pointLabels"] == [1, 0] && points.params["box"] == nil)

            // A box over empty background: an empty mask, a success, and the warning.
            let empty = try await probe.succeed(JobRequest(operation: "image.matte", inputs: ["image": image(Fixtures.twoBalls())],
                params: ["subject": ["box": ["x": 0.42, "y": 0, "width": 0.14, "height": 0.1]]]))
            let nothing = try await levels(empty)
            #expect(nothing.left == 0 && nothing.right == 0)
            #expect(empty.warnings.map(\.code) == ["nothing_found"] && empty.warnings.first?.param == "subject")
        }
    }

    @Test("matte with a subject the segmenter scores near zero: nothing_found, once, with the mask and the score as they came out")
    func matteSubjectScoredNearZero() async throws {
        func run(score: Float, box: MESValue) async throws -> (job: Job, left: Double) {
            var out: (Job, Double)?
            try await withEngine(host: FakeHost(boxScore: score)) { probe in
                let job = try await probe.succeed(JobRequest(operation: "image.matte", inputs: ["image": image(Fixtures.twoBalls())],
                                                             params: ["subject": ["box": box], "outputs": ["mask"]]))
                out = (job, try DecodedImage(try await probe.output(job, 0).1).mean(channel: 0, in: Fixtures.leftBallCore))
            }
            return try #require(out)
        }
        func score(_ job: Job) -> Double? { job.result?.effective["model_params"]?["segmenter_score"]?.numberValue }
        let onTheBall = Fixtures.leftBallBox.json

        // SAM 2.1's miss on the disc (AB-A-0301) with pixels left in the product: the warning, and nothing else changes.
        let low = try await run(score: 0.00496, box: onTheBall)
        #expect(low.left == 255)
        #expect(low.job.warnings.map(\.code) == ["nothing_found"] && low.job.warnings.first?.param == "subject")
        #expect(low.job.warnings.first?.message.contains("0.005") == true)
        #expect(score(low.job) == Double(Float(0.00496)))

        // Just under the line warns; the line itself and a normal score don't.
        #expect(try await run(score: 0.049, box: onTheBall).job.warnings.map(\.code) == ["nothing_found"])
        #expect(try await run(score: RunPlan.subjectScoreFloor, box: onTheBall).job.warnings.isEmpty)
        let normal = try await run(score: 0.32, box: onTheBall)
        #expect(normal.left == 255 && normal.job.warnings.isEmpty && score(normal.job) == Double(Float(0.32)))

        // A low score and an empty product: one warning, the empty mask's.
        let both = try await run(score: 0.00496, box: ["x": 0.42, "y": 0, "width": 0.14, "height": 0.1])
        #expect(both.left == 0 && both.job.warnings.map(\.code) == ["nothing_found"])
        #expect(both.job.warnings.first?.message.contains("the mask is empty") == true)
    }

    @Test("matte without a segmenter on the host: no subject parameter, no supports.subject, and a subject is refused (422)")
    func matteSubjectNeedsASegmenter() async throws {
        let cards = FakeHost.catalog.filter { !$0.capabilities.contains(.promptSegment) }
        try await withEngine(host: FakeHost(cards)) { probe in
            let d = try #require(probe.descriptor("image.matte"))
            #expect(d.params["properties"]?["subject"] == nil && d.params["properties"]?["outputs"] != nil)
            #expect(d.models.allSatisfy { $0.supports("subject") == nil && $0.notes == nil })
            let reply = try await probe.wire.json("POST", "jobs", JobRequest(operation: "image.matte", inputs: ["image": image()],
                                                                             params: ["subject": ["box": Fixtures.leftBallBox.json]]))
            #expect(reply.status == 422 && reply.errorCode == "unsupported_parameter" && reply.json?["error"]?["param"] == "subject")
            let report = await ConformanceRunner.run(probe, only: ["IMAGE-004", "IMAGE-020", "IMAGE-021"])
            #expect(report.results.map(\.status) == [.pass, .skip, .skip], "\(report.results.map { "\($0.id): \($0.detail ?? "")" })")
        }
    }

    @Test("Conformance: decompose on a decomposer that makes no composite refuses one (IMAGE-015's 422 branch)")
    func conformanceWithoutComposite() async throws {
        let cards = FakeHost.catalogWithoutDecomposer + [FakeHost.decomposer(maxLayers: 6, composite: false)]
        try await withEngine(host: FakeHost(cards)) { probe in
            let report = await ConformanceRunner.run(probe, only: ["IMAGE-014", "IMAGE-015", "IMAGE-016"])
            #expect(decomposeResults(report) == ["IMAGE-014": .pass, "IMAGE-015": .pass, "IMAGE-016": .pass],
                    "\(report.results.map { "\($0.id): \($0.detail ?? "")" })")
            let d = try #require(probe.descriptor("image.decompose"))
            #expect(d.outputs.map(\.name) == ["layers"])
            #expect(d.params["properties"]?["outputs"]?["items"]?["enum"] == ["layers"])
        }
    }

    @Test("decompose: hosts without a layerDecompose model (Pixel Agency's own engines) don't offer it")
    func decomposeNotOffered() async throws {
        let ops = await ImageNormalizer(host: FakeHost(FakeHost.catalogWithoutDecomposer)).descriptors()
        #expect(!ops.contains { $0.operation == "image.decompose" })
        #expect(ops.contains { $0.operation == "image.matte" })
    }

    @Test("decompose: the count from layer_count or the plan, the working bucket, layers at the input's size, the composite on request")
    func decompose() async throws {
        let host = FakeHost()
        try await withEngine(host: host) { probe in
            let d = try #require(probe.descriptor("image.decompose"))
            #expect(d.params["properties"]?["layer_count"]?["maximum"] == 12)
            #expect(d.params["properties"]?["layer_count"]?[OperationTable.maxLayerCountsKey] == ["ming-image-layer": 12])
            #expect(d.params["properties"]?["output"]?["properties"]?["media_type"]?["enum"] == ["image/png"])
            #expect(d.params["properties"]?["prompt_enhance"] == nil, "no enhancer plans layers yet")
            #expect(d.outputs.map(\.name) == ["composite", "layers"] && d.outputs.last?.max == 12)
            let plan = "Layer 1: the headline.\nLayer 2: the badge.\nLayer 3: the background."
            let job = try await probe.succeed(JobRequest(
                operation: "image.decompose", inputs: ["image": image(Fixtures.png(width: 72, height: 40)), "prompt": .text(plan)],
                params: ["quality": "draft", "outputs": ["layers", "composite"], "seed": 5]))
            let outputs = job.result?.outputs ?? []
            #expect(outputs.map(\.name) == ["layers", "layers", "layers", "composite"])
            #expect(outputs.allSatisfy { $0.width == 72 && $0.height == 40 && $0.mediaType == "image/png" })
            #expect(job.result?.effective["layer_count"] == 3)
            #expect(job.result?.effective["seed"] == 5)
            let work = try #require(host.calls.withLock { $0.last })
            #expect(work.route.capability == .layerDecompose && work.route.id == "ming-image-layer")
            #expect(work.params["prompt"]?.stringValue == plan && work.params["layerCount"] == 3 && work.params["resolution"] == 512)
            #expect(work.seed == 5)
            #expect(job.warnings.isEmpty)

            // No count and no plan: the model's own; standard is the model's own bucket; layers only by default.
            let plain = try await probe.succeed(JobRequest(operation: "image.decompose", inputs: ["image": image()],
                                                           params: ["layer_count": 5]))
            #expect(plain.result?.outputs.map(\.name) == Array(repeating: "layers", count: 5))
            #expect(plain.result?.effective["layer_count"] == 5)
            let last = try #require(host.calls.withLock { $0.last })
            #expect(last.params["resolution"] == nil && last.params["prompt"] == nil && last.params["layerCount"] == 5)
        }
    }

    @Test("decompose: transparent input pixels stay transparent in every layer, with alpha_reapplied")
    func decomposeAlpha() async throws {
        try await withEngine { probe in
            let job = try await probe.succeed(JobRequest(operation: "image.decompose", inputs: ["image": image(halfClearPNG())],
                                                         params: ["layer_count": 2]))
            #expect(job.warnings.map(\.code) == ["alpha_reapplied"])
            for output in job.result?.outputs ?? [] {
                let layer = try DecodedImage(try await probe.output(job, output.index).1)
                #expect(layer.hasAlpha && layer.width == 64)
                // The background layer covered everything; its left half is clear now, its right half not.
                let alpha = { (x: Int, y: Int) in layer.rgba[(y * layer.width + x) * 4 + 3] }
                #expect(alpha(5, 20) == 0)
                if output.index == 1 { #expect(alpha(50, 20) == 255) }
            }
        }
    }

    @Test("decompose refuses: a plan contradicting layer_count (400), above the maximum (422), a named model's limits (422); a missed count fails")
    func decomposeRefusals() async throws {
        let cards = FakeHost.catalog + [FakeHost.decomposer("small-layer", maxLayers: 4, composite: false)]
        try await withEngine(host: FakeHost(cards)) { probe in
            let schemas = probe.schemas
            func post(_ params: [String: JSONValue], prompt: String? = nil, model: String? = nil) async throws -> Wire.Reply {
                var inputs: [String: RequestInput] = ["image": image()]
                if let prompt { inputs["prompt"] = .text(prompt) }
                return try await probe.wire.json("POST", "jobs", JobRequest(operation: "image.decompose", inputs: inputs,
                                                                            params: params, model: model))
            }
            try expect(try await post(["layer_count": 2], prompt: "Decompose this image into 3 layers."), 400,
                       code: "invalid_request", "a plan of 3 against layer_count 2", schemas: schemas)
            try expect(try await post([:], prompt: "Number of layers: 13"), 422, code: "out_of_limits", "a plan of 13", schemas: schemas)
            try expect(try await post(["layer_count": 13]), 422, code: "out_of_limits", "layer_count 13", schemas: schemas)
            try expect(try await post(["layer_count": 6], model: "small-layer"), 422, code: "out_of_limits",
                       "6 layers from a model allowing 4", schemas: schemas)
            try expect(try await post(["outputs": ["layers", "composite"]], model: "small-layer"), 422,
                       code: "unsupported_parameter", "a composite from a model making none", schemas: schemas)
            try expect(try await post(["outputs": ["composite"]]), 400, code: "invalid_request", "outputs without layers",
                       schemas: schemas)
            // Unnamed, 6 layers runs on the model that allows them.
            let six = try await probe.succeed(JobRequest(operation: "image.decompose", inputs: ["image": image()], params: ["layer_count": 6]))
            #expect(six.result?.provenance.model.id == "ming-image-layer")
        }
        try await withEngine(host: FakeHost(extraLayers: 1)) { probe in
            let job = try await probe.run(JobRequest(operation: "image.decompose", inputs: ["image": image()], params: ["layer_count": 3]))
            #expect(job.error?.code == MESErrorCode.engineError.rawValue)
        }
    }

    @Test("Descriptors come from the host: research models are left out, each operation's measured default is the default")
    func descriptors() async throws {
        let ops = await ImageNormalizer(host: FakeHost()).descriptors()
        let generate = try #require(ops.first { $0.operation == "image.generate" })
        #expect(generate.models.first { $0.isDefault == true }?.id == "z-image-turbo")
        #expect(!generate.models.contains { $0.id == "qwen-image-2.1" })
        #expect(ops.first { $0.operation == "image.upscale" }?.models.first { $0.isDefault == true }?.id == "realplksr-upscale")
        // No enhancer: no prompt_enhance, and no preview operation.
        #expect(generate.params["properties"]?[ImageProfile.Param.promptEnhance] == nil)
        #expect(!ops.contains { $0.operation == PromptEnhancement.preview })

        let research = await ImageNormalizer(host: FakeHost(), options: .init(allowResearch: true)).descriptors()
        let named = research.first { $0.operation == "image.generate" }?.models.first { $0.id == "qwen-image-2.1" }
        #expect(named?.namedOnly == true && named?.license.commercialUse == .no)
    }

    @Test("generate: the size snaps to the envelope with size_snapped; the seed is the job's; the weights' revision is provenance")
    func generate() async throws {
        let host = FakeHost()
        try await withEngine(host: host) { probe in
            let job = try await probe.succeed(JobRequest(
                operation: "image.generate", inputs: ["prompt": .text("a lighthouse")],
                params: ["size": ["width": 500, "height": 300], "count": 2, "seed": 7]))
            #expect(job.warnings.map(\.code) == ["size_snapped"])
            #expect(job.result?.effective["size"] == ["width": 496, "height": 288])
            #expect(job.result?.outputs.count == 2 && job.result?.outputs.allSatisfy { $0.width == 496 && $0.height == 288 } == true)
            #expect(host.calls.withLock { $0.suffix(2).map(\.seed) } == [7, 8])
            #expect(job.result?.provenance.model.revision == String(repeating: "ab", count: 20))
        }
    }

    @Test("generate draft: Klein 4B's one-step RDM where it's registered, else Klein 4B (AB-R-1056)")
    func generateDraft() async throws {
        let draft = JobRequest(operation: "image.generate", inputs: ["prompt": .text("a lighthouse")],
                               params: ["size": ["width": 256, "height": 256], "quality": "draft"])
        let withRDM = FakeHost(FakeHost.catalog + [FakeHost.model("klein-4b-rdm", [.textToImage], guidance: 1, gb: 8)])
        try await withEngine(host: withRDM) { probe in
            _ = try await probe.succeed(draft)
            #expect(withRDM.calls.withLock { $0.last?.route.id } == "klein-4b-rdm")
        }
        let without = FakeHost()
        try await withEngine(host: without) { probe in
            _ = try await probe.succeed(draft)
            #expect(without.calls.withLock { $0.last?.route.id } == "klein-4b")
        }
        let standard = FakeHost(FakeHost.catalog + [FakeHost.model("klein-4b-rdm", [.textToImage], guidance: 1, gb: 8)])
        try await withEngine(host: standard) { probe in
            _ = try await probe.succeed(JobRequest(operation: "image.generate", inputs: ["prompt": .text("a lighthouse")],
                                                   params: ["size": ["width": 256, "height": 256]]))
            #expect(standard.calls.withLock { $0.last?.route.id } == "z-image-turbo")
        }
    }

    @Test("edit takes the first image's size; upscale is exactly ×scale; scratches detect, then inpaint")
    func plans() async throws {
        let host = FakeHost()
        try await withEngine(host: host) { probe in
            let edit = try await probe.succeed(JobRequest(operation: "image.edit",
                                                          inputs: ["images": image(Fixtures.png(width: 80, height: 48)),
                                                                   "instruction": .text("make it green")]))
            #expect(edit.result?.outputs.first?.width == 80 && edit.result?.outputs.first?.height == 48)
            let up = try await probe.succeed(JobRequest(operation: "image.upscale", inputs: ["image": image(Fixtures.png(width: 30, height: 20))],
                                                        params: ["scale": 4]))
            #expect(up.result?.outputs.first?.width == 120 && up.result?.outputs.first?.height == 80)
            _ = try await probe.succeed(JobRequest(operation: "image.restore", inputs: ["image": image()], params: ["kind": "scratches"]))
            #expect(host.calls.withLock { $0.suffix(2).map(\.route.capability) } == [.defectDetect, .imageInpaint])
        }
    }

    @Test("Prompt enhancement through the caller's enhancer: the backbone is routed, prepared and reported as a helper")
    func enhancement() async throws {
        let host = FakeHost(), enhancer = FakeEnhancer()
        try await withEngine(host: host, enhancer: enhancer) { probe in
            let job = try await probe.succeed(JobRequest(operation: "image.generate", inputs: ["prompt": .text("a lighthouse")],
                                                         params: ["size": ["width": 256, "height": 256], "prompt_enhance": "on"]))
            #expect(enhancer.calls.withLock { $0 } == ["tiny-llm"])
            #expect(host.prepared.withLock { $0.first } == "tiny-llm", "the backbone loads before the image model")
            #expect(job.result?.effective["prompt"]?.stringValue == FakeEnhancer.rewrite)
            #expect(job.warnings.map(\.code).contains("prompt_rewritten"))
            #expect(host.calls.withLock { $0.last?.params["prompt"]?.stringValue } == FakeEnhancer.rewrite)
            let off = try await probe.succeed(JobRequest(operation: "image.generate", inputs: ["prompt": .text("a lighthouse")],
                                                         params: ["size": ["width": 256, "height": 256], "prompt_enhance": "off"]))
            #expect(off.result?.effective["prompt"] == nil && host.calls.withLock { $0.last?.params["prompt"] } == "a lighthouse")
        }
    }

    @Test("edit: the enhancer decides. A profile that rewrites an instruction from its words is called, and the others still report needs_vision (AB-A-0303)")
    func editEnhancement() async throws {
        let host = FakeHost(FakeHost.catalog + [FakeHost.maskedEditor()]), enhancer = EditEnhancer()
        func edit(_ model: String, _ mode: String? = nil) -> JobRequest {
            JobRequest(operation: "image.edit", inputs: ["images": image(Fixtures.png(width: 80, height: 48)), "instruction": .text("make it green")],
                       params: mode.map { ["prompt_enhance": .string($0), "seed": 3] } ?? ["seed": 3], model: model)
        }
        try await withEngine(host: host, enhancer: enhancer) { probe in
            // Declared on edit while a profile that rewrites edits is on, with its offer's note.
            let d = try #require(probe.descriptor("image.edit"))
            #expect(d.params["properties"]?[ImageProfile.Param.promptEnhance] != nil)
            #expect(d.models.first { $0.id == "fibo-2-dev" }?.notes?.contains("effective.instruction") == true)
            #expect(d.models.first { $0.id == "klein-4b" }?.notes?.contains("effective.instruction") != true)

            // auto, a recommended profile: the enhancer is called for the edit, before the edit model loads.
            host.prepared.withLock { $0 = [] }
            let job = try await probe.succeed(edit("fibo-2-dev"))
            #expect(enhancer.calls.withLock { $0 } == [.imageEdit])
            #expect(host.prepared.withLock { $0 } == ["tiny-llm", "fibo-2-dev"])
            #expect(job.result?.effective["instruction"]?.stringValue == EditEnhancer.rewrite)
            #expect(job.result?.effective["prompt_enhance"] == "auto")
            #expect(job.warnings.map(\.code) == ["prompt_rewritten"] && job.warnings.first?.param == "instruction")
            #expect(host.calls.withLock { $0.last?.params["prompt"]?.stringValue } == EditEnhancer.rewrite)
            let record = job.result?.effective["model_params"]?["prompt_enhancement"]
            #expect(record?["outcome"] == "enhanced" && record?["profile"] == "fibo2" && record?["applied"] == true)
            #expect(job.result?.provenance.helpers?.map(\.id) == ["tiny-llm"])
            #expect(job.result?.provenance.helpers?.first?.role == "prompt_enhance")
            // A rewrite's suggested size isn't the edit's: the first image sets it.
            #expect(job.result?.outputs.first?.width == 80 && job.result?.outputs.first?.height == 48)
            #expect(job.result?.effective["size"] == nil)

            // off: as typed, and nobody is called.
            let off = try await probe.succeed(edit("fibo-2-dev", "off"))
            #expect(off.result?.effective["instruction"] == nil && off.warnings.isEmpty)
            #expect(host.calls.withLock { $0.last?.params["prompt"] } == "make it green")
            #expect(enhancer.calls.withLock { $0.count } == 1)

            // Another profile's edit: asked, answers needs_vision, as typed; under on, the warning says why.
            enhancer.asked.withLock { $0 = [] }
            let auto = try await probe.succeed(edit("klein-4b"))
            #expect(enhancer.asked.withLock { $0 }.contains("klein"))
            #expect(auto.result?.effective["model_params"]?["prompt_enhancement"]?["outcome"] == "needs_vision")
            #expect(auto.result?.effective["instruction"] == nil && auto.warnings.isEmpty)
            let on = try await probe.succeed(edit("klein-4b", "on"))
            #expect(on.result?.effective["model_params"]?["prompt_enhancement"]?["outcome"] == "needs_vision")
            #expect(on.warnings.map(\.code) == ["prompt_enhance_ignored"] && on.result?.provenance.helpers == nil)
            #expect(on.warnings.first?.message.contains("need to see the image") == true)
            #expect(host.calls.withLock { $0.last?.params["prompt"] } == "make it green")
            #expect(enhancer.calls.withLock { $0.count } == 1)
            // A profile with no edit rewrite at all: as typed, and on still says so.
            let none = try await probe.succeed(edit("mage-flow-edit-turbo", "on"))
            #expect(none.result?.effective["model_params"]?["prompt_enhancement"]?["outcome"] == "no_instruction")
            #expect(none.warnings.map(\.code) == ["prompt_enhance_ignored"] && enhancer.calls.withLock { $0.count } == 1)
            #expect(d.models.first { $0.id == "mage-flow-edit-turbo" }?.notes?.contains("effective.instruction") != true)

            // The descriptor Gaea will serve (prompt_enhance on edit, a masked editor among fill's offers) still conforms.
            let report = await ConformanceRunner.run(probe)
            let failed = report.results.filter { $0.status == .fail }.map { "\($0.id): \($0.detail ?? "")" }
            #expect(failed.isEmpty, "\(failed.joined(separator: "\n"))")
            #expect(report.conformsToBase && report.conformsToImage == true)
        }
        // With an enhancer whose profiles rewrite no edit, image.edit is as it was: no prompt_enhance.
        try await withEngine(host: FakeHost(), enhancer: FakeEnhancer()) { probe in
            #expect(probe.descriptor("image.edit")?.params["properties"]?[ImageProfile.Param.promptEnhance] == nil)
        }
    }

    @Test("fill and extend offers say whether they use the prompt: an edit model true, an inpainter false, and none true without an edit model (AB-A-0359)")
    func offersSayWhetherTheyUseThePrompt() async throws {
        func uses(_ probe: Probe, _ operation: String) throws -> [String: Bool?] {
            let d = try #require(probe.descriptor(operation))
            return Dictionary(uniqueKeysWithValues: d.models.map { ($0.id, $0.supports(ImageProfile.SupportsKey.prompt)?.boolValue) })
        }
        // An inpainter alone (Gaea with the Forge pack only): no offer says it uses a prompt.
        let inpainterOnly = FakeHost.catalog.filter { !$0.capabilities.contains(.imageEdit) }
        try await withEngine(host: FakeHost(inpainterOnly)) { probe in
            #expect(try uses(probe, "image.fill") == ["lama-inpaint": false])
            #expect(try uses(probe, "image.extend") == ["lama-inpaint": false])
            // A prompted fill still runs there, and says the prompt did nothing.
            let job = try await probe.succeed(JobRequest(operation: "image.fill", inputs: [
                "image": image(), "mask": .one(.inline(mediaType: "image/png", data: Fixtures.mask())), "prompt": .text("a small cactus")]))
            #expect(job.warnings.map(\.code) == [ImageProfile.WarningCode.promptIgnored] && job.result?.provenance.model.id == "lama-inpaint")
            #expect(job.result?.provenance.substitutedFor == nil)
            let report = await ConformanceRunner.run(probe, only: ["IMAGE-022"])
            #expect(report.results.map(\.status) == [.pass], "\(report.results.map { "\($0.id): \($0.detail ?? "")" })")
            #expect(report.results.first?.detail == "ran: image.fill lama-inpaint, image.extend lama-inpaint.")
        }
        // With edit models beside it (FLUX.2 Klein added): they say so, and the inpainter doesn't.
        let withKlein = FakeHost.catalog + [FakeHost.model("klein-4b-base", [.textToImage, .imageEdit], guidance: 4, gb: 8)]
        try await withEngine(host: FakeHost(withKlein)) { probe in
            for operation in ["image.fill", "image.extend"] {
                let stated = try uses(probe, operation)
                #expect(stated["lama-inpaint"] == false && stated["klein-4b"] == true && stated["klein-4b-base"] == true, "\(stated)")
                #expect(stated.values.allSatisfy { $0 != nil }, "every \(operation) offer states the key: \(stated)")
            }
            // Only fill and extend carry the key.
            for d in probe.operations where !["image.fill", "image.extend"].contains(d.operation) {
                #expect(d.models.allSatisfy { $0.supports(ImageProfile.SupportsKey.prompt) == nil }, "\(d.operation)")
            }
            let report = await ConformanceRunner.run(probe, only: ["IMAGE-022"])
            #expect(report.results.map(\.status) == [.pass], "\(report.results.map { "\($0.id): \($0.detail ?? "")" })")
        }
    }

    @Test("A fallback names the model that painted: provenance.model is the inpainter, substituted_for the chosen model, on fill, extend and erase (AB-A-0358)")
    func fallbackNamesWhatPainted() async throws {
        let mask: RequestInput = .one(.inline(mediaType: "image/png", data: Fixtures.mask()))
        let idle = FakeHost(echoEdits: ["klein-4b", "mage-flow-edit-turbo"])
        try await withEngine(host: idle) { probe in
            func check(_ job: Job, chosen: String) {
                let p = job.result?.provenance
                #expect(job.plan?.model.id == chosen, "the plan still names the chosen model")
                #expect(p?.model.id == "lama-inpaint" && p?.model.title == "Lama-Inpaint")
                #expect(p?.model.license.spdx == "Apache-2.0" && p?.model.revision == String(repeating: "ab", count: 20))
                #expect(p?.substitutedFor?.id == chosen && p?.helpers == nil && p?.seed == nil)
                // The fallback is the warning; a prompt the inpainter didn't use is not also prompt_ignored.
                #expect(job.warnings.map(\.code) == [BaseWarningCode.modelFallback], "\(job.warnings)")
                #expect(job.result?.effective["model_params"]?["fallback"] == "lama-inpaint")
            }
            // A prompted fill with no model named runs on Klein, which hands the marker back twice.
            let fill = try await probe.succeed(JobRequest(operation: "image.fill", inputs: ["image": image(), "mask": mask, "prompt": .text("a red mug")],
                                                          params: ["seed": 3]))
            check(fill, chosen: "klein-4b")
            // The four-sided prompted extend of AB-A-0358.
            let extend = try await probe.succeed(JobRequest(operation: "image.extend", inputs: ["image": image(), "prompt": .text("more of the kitchen")],
                                                            params: ["canvas": ["left": 16, "top": 16, "right": 16, "bottom": 16], "seed": 3]))
            check(extend, chosen: "klein-4b")
            #expect(extend.result?.effective["model_params"]?["seam"] == nil, "nothing was bridged: the inpainter filled the border")
            // Erase by name shares the fallback.
            let erase = try await probe.succeed(JobRequest(operation: "image.erase", inputs: ["image": image(), "mask": mask],
                                                           params: ["quality": "best"]))
            check(erase, chosen: "mage-flow-edit-turbo")
            // BASE-020 holds for a job that fell back, when the suite's own fill does.
            let report = await ConformanceRunner.run(probe, only: ["BASE-020", "IMAGE-001"])
            #expect(report.failed == 0, "\(report.results.map { "\($0.id): \($0.detail ?? "")" })")
        }
    }

    @Test("A prompted extend names the inpainter that bridged its seam as a helper with the role seam; a job without a bridge names none (AB-A-0358)")
    func seamIsAHelper() async throws {
        try await withEngine { probe in
            let job = try await probe.succeed(JobRequest(operation: "image.extend", inputs: ["image": image(), "prompt": .text("a wooden chair")],
                                                         params: ["canvas": ["left": 0, "top": 0, "right": 32, "bottom": 0], "seed": 3]))
            let p = try #require(job.result?.provenance)
            #expect(p.model.id == "klein-4b" && p.substitutedFor == nil && p.seed == 3 && job.warnings.isEmpty)
            #expect(p.helpers == [HelperRef(id: "lama-inpaint", title: "Lama-Inpaint", revision: String(repeating: "ab", count: 20),
                                            license: ImageNormalizer.license(FakeHost.model("lama-inpaint", [.imageInpaint])),
                                            role: ImageProfile.HelperRole.seam)])
            #expect(job.result?.effective["model_params"]?["seam"] == "lama-inpaint")
            // Without a prompt the inpainter is the job's model, and nothing is a helper.
            let plain = try await probe.succeed(JobRequest(operation: "image.extend", inputs: ["image": image()],
                                                           params: ["canvas": ["left": 0, "top": 0, "right": 32, "bottom": 0]]))
            #expect(plain.result?.provenance.model.id == "lama-inpaint" && plain.result?.provenance.helpers == nil)
        }
    }

    @Test("The inpainter is under the request's policy: a fallback it can't serve fails policy_unmet, and a seam it can't bridge is skipped")
    func inpainterUnderPolicy() async throws {
        // A host whose only inpainter is research-licensed.
        let cards = FakeHost.catalog.filter { $0.id != "lama-inpaint" } + [FakeHost.model("lama-inpaint", [.imageInpaint], license: FakeHost.research)]
        let mask: RequestInput = .one(.inline(mediaType: "image/png", data: Fixtures.mask()))
        let commercial = Policy(license: .commercialUse)
        try await withEngine(host: FakeHost(cards, echoEdits: ["klein-4b"], routesRestricted: true)) { probe in
            let reply = try await probe.wire.json("POST", "jobs", JobRequest(
                operation: "image.fill", inputs: ["image": image(), "mask": mask, "prompt": .text("a red mug")], model: "klein-4b", policy: commercial))
            #expect(reply.status == 201)
            let job = try await probe.settle(try reply.decode(Job.self))
            #expect(job.outcome == .failed && job.error?.code == "policy_unmet", "\(String(describing: job.error))")
            #expect(job.error?.message.contains("LicenseRef-Qwen-Research") == true)
        }
        try await withEngine(host: FakeHost(cards, routesRestricted: true)) { probe in
            let job = try await probe.succeed(JobRequest(
                operation: "image.extend", inputs: ["image": image(), "prompt": .text("more sky")],
                params: ["canvas": ["left": 0, "top": 0, "right": 32, "bottom": 0]], model: "klein-4b", policy: commercial))
            #expect(job.warnings.map(\.code) == [BaseWarningCode.helperSkippedByPolicy] && job.result?.provenance.helpers == nil)
            #expect(job.result?.provenance.model.id == "klein-4b" && job.result?.effective["model_params"]?["seam"] == nil)
        }
    }

    @Test("fill and extend through an edit model's own mask: the mask reaches a model that declares it and the marker doesn't; a model without it runs as before (AB-A-0299)")
    func maskedEdit() async throws {
        let marker: [UInt8] = [255, 0, 255, 255]
        /// How many of `image`'s pixels are the magenta marker.
        func marked(_ image: ModelImage?) throws -> Int {
            let p = try Media.pixels(try #require(image))
            return (0..<(p.width * p.height)).count { Array(p.rgba[($0 * 4)..<($0 * 4 + 4)]) == marker }
        }
        func fill(_ model: String, prompt: String? = "a red mug") -> JobRequest {
            var inputs: [String: RequestInput] = ["image": image(), "mask": .one(.inline(mediaType: "image/png", data: Fixtures.mask()))]
            if let prompt { inputs["prompt"] = .text(prompt) }
            return JobRequest(operation: "image.fill", inputs: inputs, params: ["seed": 11], model: model)
        }
        let original = try Media.pixels(ModelImage(format: .png, data: Fixtures.png()))
        let host = FakeHost(FakeHost.catalog + [FakeHost.maskedEditor()])
        try await withEngine(host: host) { probe in
            // With the fact: the picture as it is, the hole as the mask, the prompt as the instruction.
            let job = try await probe.succeed(fill("fibo-2-dev"))
            var work = try #require(host.calls.withLock { $0.last })
            #expect(work.route.id == "fibo-2-dev" && work.route.capability == .imageEdit && work.seed == 11)
            #expect(work.inputs["images"]?.count == 1 && work.inputs["mask"]?.count == 1)
            #expect(try Media.pixels(try #require(work.inputs["images"]?.first)) == original)
            #expect(try marked(work.inputs["images"]?.first) == 0)
            let mask = try Media.mask(ModelMatte(data: try #require(work.inputs["mask"]?.first).data), width: 64, height: 48)
            #expect(mask.values[10 * 64 + 5] == 0 && mask.values[10 * 64 + 60] == 255)
            #expect(work.params["prompt"] == "a red mug")
            #expect(job.warnings.isEmpty && job.result?.effective["model_params"]?["masked_edit"] == true)
            #expect(host.calls.withLock { $0.count } == 1)
            // Composited through the mask: the kept half is the picture's, the masked half the model's.
            let out = try DecodedImage(try await probe.output(job, 0).1)
            #expect(out.width == 64 && out.height == 48)
            #expect(Array(out.rgba[(10 * 64 + 5) * 4..<(10 * 64 + 5) * 4 + 3]) == Array(original.rgba[(10 * 64 + 5) * 4..<(10 * 64 + 5) * 4 + 3]))
            #expect(out.rgba[(10 * 64 + 60) * 4 + 1] > 150 && out.rgba[(10 * 64 + 60) * 4] < 110)

            // No prompt: the engine's own wording, with no marker in it.
            _ = try await probe.succeed(fill("fibo-2-dev", prompt: nil))
            work = try #require(host.calls.withLock { $0.last })
            #expect(work.params["prompt"]?.stringValue == MaskedEdit.fill && !MaskedEdit.fill.contains("magenta"))
            #expect(work.inputs["mask"]?.count == 1)

            // Without the fact: as before. The marker in the picture, the marker's instruction, no mask.
            let before = try await probe.succeed(fill("klein-4b"))
            work = try #require(host.calls.withLock { $0.last })
            #expect(work.route.id == "klein-4b" && work.inputs["mask"] == nil)
            #expect(try marked(work.inputs["images"]?.first) == 32 * 48)
            #expect(work.params["prompt"]?.stringValue?.hasPrefix("Replace the bright magenta area with a red mug.") == true)
            #expect(before.result?.effective["model_params"]?["masked_edit"] == nil)

            // Extend: the padded canvas as it is, the new border as the mask; LaMa still bridges the seam.
            let extended = try await probe.succeed(JobRequest(operation: "image.extend", inputs: ["image": image(), "prompt": .text("more sky")],
                                                              params: ["canvas": ["left": 0, "top": 0, "right": 32, "bottom": 0]], model: "fibo-2-dev"))
            let runs = host.calls.withLock { Array($0.suffix(2)) }
            #expect(runs.map(\.route.id) == ["fibo-2-dev", "lama-inpaint"])
            #expect(try marked(runs[0].inputs["images"]?.first) == 0)
            let border = try Media.mask(ModelMatte(data: try #require(runs[0].inputs["mask"]?.first).data), width: 96, height: 48)
            #expect(border.values[10 * 96 + 60] == 0 && border.values[10 * 96 + 70] == 255)
            #expect(runs[0].params["prompt"] == "Continue the scene seamlessly into the masked area, showing more sky. Keep everything else unchanged.")
            #expect(extended.result?.outputs.first?.width == 96 && extended.result?.effective["model_params"]?["masked_edit"] == true)
            #expect(!extended.warnings.contains { $0.code == "model_fallback" })
            let klein = try await probe.succeed(JobRequest(operation: "image.extend", inputs: ["image": image(), "prompt": .text("more sky")],
                                                           params: ["canvas": ["left": 0, "top": 0, "right": 32, "bottom": 0]], model: "klein-4b"))
            let marks = host.calls.withLock { Array($0.suffix(2)) }
            #expect(marks[0].route.id == "klein-4b" && marks[0].inputs["mask"] == nil)
            #expect(try marked(marks[0].inputs["images"]?.first) == 32 * 48)
            #expect(klein.result?.effective["model_params"]?["masked_edit"] == nil)
        }
        // A model that hands the area back twice: LaMa fills it, and the warning says why. No marker check ran.
        let idle = FakeHost(FakeHost.catalog + [FakeHost.maskedEditor()], echoEdits: ["fibo-2-dev"])
        try await withEngine(host: idle) { probe in
            let job = try await probe.succeed(fill("fibo-2-dev"))
            #expect(idle.calls.withLock { $0.map(\.route.id) } == ["fibo-2-dev", "fibo-2-dev", "lama-inpaint"])
            #expect(idle.calls.withLock { $0.prefix(2).map(\.seed) } == [11, 12])
            #expect(job.warnings.map(\.code) == ["model_fallback"])
            #expect(job.warnings.first?.message.contains("handed the area back unchanged twice") == true)
            #expect(job.result?.effective["model_params"]?["fallback"] == "lama-inpaint")
            #expect(job.result?.effective["model_params"]?["rejected"] == "unchanged")
        }
        // A result at another framing than the one asked for can't be laid over the mask.
        #expect(MaskedEdit.reframed(1024, 1024, asked: (1024, 768)) && !MaskedEdit.reframed(512, 384, asked: (1024, 768)))
        #expect(!MaskedEdit.reframed(1008, 768, asked: (1024, 768)))
        // A picture off the model's grid: 500×300 runs at 496×288, and an answer at either size is the picture's framing.
        let off = FakeHost(FakeHost.catalog + [FakeHost.maskedEditor()], echoEdits: ["fibo-2-dev"])
        try await withEngine(host: off) { probe in
            let job = try await probe.succeed(JobRequest(
                operation: "image.fill", inputs: ["image": image(Fixtures.png(width: 500, height: 300)),
                                                  "mask": .one(.inline(mediaType: "image/png", data: Fixtures.mask(width: 500, height: 300)))],
                params: ["seed": 1], model: "fibo-2-dev"))
            #expect(MaskedEdit.reframed(500, 300, asked: (496, 288)))
            #expect(off.calls.withLock { $0.first?.width } == 496 && off.calls.withLock { $0.first?.height } == 288)
            #expect(job.result?.effective["model_params"]?["rejected"] == "unchanged", "the echo is unchanged, not reframed")
        }
    }

    @Test("A host's MES error reaches the client with its code; anything else is engine_error")
    func hostErrors() async throws {
        try await withEngine(host: FakeHost(failure: MESError(.noCapacity, "busy"))) { probe in
            let job = try await probe.run(JobRequest(operation: "image.restore", inputs: ["image": image()]))
            #expect(job.error?.code == MESErrorCode.noCapacity.rawValue)
        }
        struct Odd: Error {}
        #expect((ImageNormalizer.mesError(Odd()) as? MESError)?.code == MESErrorCode.engineError.rawValue)
        #expect((ImageNormalizer.mesError(NormalizerError.input("bad")) as? MESError)?.code == MESErrorCode.inputInvalid.rawValue)
    }

    @Test("PNG outputs: an opaque picture is RGB (colour type 2) with the same pixels, at 8 and 16 bits; one transparent pixel keeps RGBA; JPEG is unchanged")
    func opaquePNGs() async throws {
        /// The PNG's bit depth and colour type, from its IHDR (signature 8, length 4, "IHDR" 4, width 4, height 4).
        func ihdr(_ png: Data) -> (bitDepth: Int, colourType: Int) {
            #expect(png.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) && png[12..<16] == Data("IHDR".utf8))
            return (Int(png[24]), Int(png[25]))
        }
        func decoded(_ png: Data) throws -> (image: CGImage, hasAlpha: Bool?) {
            let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            return (try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)), props?[kCGImagePropertyHasAlpha] as? Bool)
        }

        // 8 bits: every colour value somewhere, all opaque.
        var opaque = Pixels(width: 37, height: 23)
        for i in opaque.rgba.indices { opaque.rgba[i] = i % 4 == 3 ? 255 : UInt8((i * 37 + i / 97) % 256) }
        let rgb = Media.encode(opaque, mediaType: "image/png")
        #expect(ihdr(rgb) == (8, 2))
        let (rgbImage, rgbHasAlpha) = try decoded(rgb)
        #expect(rgbHasAlpha != true && [.none, .noneSkipLast].contains(rgbImage.alphaInfo))   // ImageIO leaves HasAlpha out
        #expect(Pixels(rgbImage) == opaque)
        #expect(rgb.count < Media.encode(opaque.cgImage, mediaType: "image/png").count)

        // One transparent pixel: still RGBA, its alpha kept, every other pixel exact.
        var holed = opaque
        holed.rgba.replaceSubrange(4 * 40..<4 * 41, with: [0, 0, 0, 0])
        let rgba = Media.encode(holed, mediaType: "image/png")
        #expect(ihdr(rgba) == (8, 6))
        let (rgbaImage, rgbaHasAlpha) = try decoded(rgba)
        #expect(rgbaHasAlpha == true)
        #expect(Pixels(rgbaImage) == holed)

        // A half-transparent pixel keeps its alpha too (its colour is re-premultiplied, so only the alpha is compared).
        var soft = opaque
        soft.rgba[4 * 7 + 3] = 128
        for c in 0..<3 { soft.rgba[4 * 7 + c] = min(soft.rgba[4 * 7 + c], 128) }
        let softPNG = Media.encode(soft, mediaType: "image/png")
        #expect(ihdr(softPNG) == (8, 6))
        #expect(Pixels(try decoded(softPNG).image).rgba[4 * 7 + 3] == 128)

        // 16 bits: an opaque picture is 16-bit RGB with the same values; a transparent one 16-bit RGBA.
        var deep = DeepPixels(width: 19, height: 11)
        for i in deep.rgba.indices { deep.rgba[i] = i % 4 == 3 ? .max : UInt16((i * 4099 + 17) % 65536) }
        #expect(deep.carriesMoreThanEightBits)
        let deepRGB = Media.encode(deep, mediaType: "image/png")
        #expect(ihdr(deepRGB) == (16, 2))
        #expect(DeepPixels(try decoded(deepRGB).image).rgba == deep.rgba)
        var deepHoled = deep
        deepHoled.rgba.replaceSubrange(0..<4, with: [0, 0, 0, 0])
        let deepRGBA = Media.encode(deepHoled, mediaType: "image/png")
        #expect(ihdr(deepRGBA) == (16, 6))
        #expect(DeepPixels(try decoded(deepRGBA).image).rgba == deepHoled.rgba)

        // The outputs the profile defines as RGBA keep alpha even when opaque: decompose's layers, matte's extract.
        #expect(ihdr(Media.encode(opaque, mediaType: "image/png", alwaysRGBA: true)) == (8, 6))
        #expect(Pixels(try decoded(Media.encode(opaque, mediaType: "image/png", alwaysRGBA: true)).image) == opaque)

        // JPEG and TIFF are written exactly as before.
        #expect(Media.encode(opaque, mediaType: "image/jpeg") == Media.encode(opaque.cgImage, mediaType: "image/jpeg"))
        #expect(Media.encode(deep, mediaType: "image/tiff") == Media.encode(deep.cgImage, mediaType: "image/tiff"))

        // Through the engine: an opaque input's restore comes back as an RGB PNG; a half-clear one's as RGBA.
        try await withEngine { probe in
            let plain = try await probe.succeed(JobRequest(operation: "image.restore", inputs: ["image": image()]))
            #expect(ihdr(try await probe.output(plain, 0).1) == (8, 2))
            let clear = try await probe.succeed(JobRequest(operation: "image.restore", inputs: ["image": image(halfClearPNG())]))
            let png = try await probe.output(clear, 0).1
            #expect(ihdr(png) == (8, 6))
            #expect(try DecodedImage(png).rgba[(20 * 64 + 5) * 4 + 3] == 0)
            // decompose of an opaque input: the layers stay RGBA (Image §3.2), the composite is RGB.
            let layered = try await probe.succeed(JobRequest(operation: "image.decompose", inputs: ["image": image()],
                                                             params: ["layer_count": 2, "outputs": ["layers", "composite"]]))
            #expect(Set(layered.result?.outputs.map(\.name) ?? []) == ["layers", "composite"])
            for output in layered.result?.outputs ?? [] {
                #expect(ihdr(try await probe.output(layered, output.index).1) == (8, output.name == "layers" ? 6 : 2), "\(output.name)")
            }
        }
    }

    @Test("The pieces: envelopes fit and clamp, tiles cover each axis, the namer's reply is a noun phrase, adapters' prompts")
    func pieces() {
        let envelope = ModelCard.Envelope(maxPixels: 1024 * 1024, multipleOf: 16)
        #expect(envelope.fit(width: 500, height: 300)! == (496, 288))
        #expect(envelope.fit(width: 2048, height: 2048) == nil)
        #expect(envelope.clamp(width: 2048, height: 1024) == (1440, 720))
        let square = ModelCard.Envelope(maxPixels: 1024 * 1024, requiresSquare: true)
        #expect(square.clamp(width: 900, height: 600) == (592, 592))

        let (starts, tile) = Creative.layout(3000, maxTile: 1024, overlap: 128)
        #expect(starts.first == 0 && starts.last! + tile == 3000 && tile <= 1024 && tile % 16 == 0)
        #expect(Erase.objectName("A red mug.\nIt sits on the table.") == "red mug")
        #expect(Erase.objectName("") == "object")
        #expect(Describe.parse("not json")["caption"] == "not json")
        #expect(OperationTable.statedLayerCount("Decompose this image into 4 layers. Layer 1: text.") == 4)
        #expect(OperationTable.statedLayerCount("Number of layers: 6\nLayer 1: the logo") == 6)
        #expect(OperationTable.statedLayerCount("Layer 1: the headline. Layer 2: the badge.") == 2)
        #expect(OperationTable.statedLayerCount("Split the layer 2 of the design") == nil)

        let trigger = ModelCard.Adapter(id: "x:y", title: "Y", capabilities: [.textToImage], trigger: "mrth",
                                        license: "Apache-2.0", commercialUse: "allowed")
        #expect(Adapters.prompt("a fox", for: [trigger]) == ("mrth a fox", ["x:y"]))
        #expect(!Adapters.isOptIn(trigger) && Adapters.license(trigger).commercialUse == .yes)
    }
}
