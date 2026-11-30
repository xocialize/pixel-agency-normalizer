# Pixel Agency Normalizer

The host half of the reference engine for the [Media Engine Specification](https://github.com/xocialize/media-engine-spec)'s
Image profile, as a Swift package with **no MLX in its dependency graph**. MES operations and vocabulary come in, model
runs go out, and the profile's rules are enforced on whatever the models return.

It holds what used to be `pixel-agency-image-engine`'s normalizer (v0.9.1): `OperationTable`, `ImageNormalizer` and the
host side of each job's plan (`RunPlan`). The caller supplies the models. Three hosts link it (decision G-20, AB-D-0182;
work order AB-T-0359):

| Host | How its models run |
|---|---|
| [pixel-agency-image-engine](https://github.com/xocialize/pixel-agency-image-engine) | In process, over mlx-image-runtime (`RuntimeModelHost`) |
| [Pixel Agency Desktop](https://github.com/xocialize/pixel-agency-desktop)'s built-in engine | In process, over ForgeCore's processing tiers |
| [Gaea](https://github.com/xocialize-code/gaea) | In plugin processes: each model is a plugin offer, and helpers are offers too |

## What it does

- **Descriptors** from the host's models: one offer for each model that serves the operation's capability, with its
  licence in MES terms, its quality tiers and the measured default for each tier. Research and work-in-progress models
  are offered only when the operator opts in, and then `named_only`.
- **Validation and the default model**: 16 bits only where a model keeps them, a restore's model chosen by `kind`, fill
  and extend with a prompt sent to an edit model, drawn content upscaled on its own ladder, erase at best by name.
- **Each job's plan**: sizes snapped to the model's envelope (`size_snapped`), black-mask pixels kept exactly, exact
  ×scale upscales, upright sRGB in and out, alpha re-applied, adapters (LoRA) with IC slots, prompt enhancement, erase by
  name, and the creative upscale (tiles, colour lock, faces and text kept).
- **Layers** (`image.decompose`, Image §3.2, MESKit 0.6.0): offered when the host has a `layerDecompose` model. The
  descriptor's `layer_count` maximum is the most any offer allows (`ModelCard.maxLayerCount`) and `composite` is listed
  only when an offer makes one (`producesComposite`). Each job gets exactly the count asked for (from `layer_count` or the
  prompt's plan) or fails, every layer at the input's size with straight alpha, and transparent input pixels kept
  transparent (`alpha_reapplied`).
- **Residency**: one heavy model in memory at a time, idle models released. A host whose own scheduler owns memory
  keeps `ModelHost`'s default hooks, which hold nothing resident.

## The API

```swift
import PixelAgencyNormalizer

let normalizer = ImageNormalizer(host: myHost, enhancer: myEnhancer, options: .init(allowResearch: false))
// It is an MESEngineCore `MediaEngine`: serve it with MESEngineKit, or in process with MESInProcess.
```

| Type | What it is |
|---|---|
| `ImageNormalizer` | The `MediaEngine`: `descriptors()`, `validate`, `defaultModel`, `run`, `prefetch`, `unload`, `residentModels()`. `Options` covers research models, the operator's enabled set (`ModelEnablement`), residency, the 16-bit and tiled models, and the enhancer's timeouts. |
| `ModelHost` | What the caller supplies: `models()`, `model(_:)`, `route(_:model:)`, `prepare`, `run`, and optional residency hooks (`residentPackages`, `evict`, `fit`, `footprints`, `modelID(forPackage:)`). |
| `ModelCard`, `ModelRoute`, `ModelWork`, `ModelResult`, `ModelImage`, `ModelMatte`, `ModelProgress`, `ModelFit`, `ModelCapability` | The values that cross the seam. Capabilities use MLXEngine's names (MLXToolKit `Capability` raw values), so a host maps them by `rawValue`. |
| `PromptEnhancing`, `PromptProfile`, `PromptRewrite`, `PromptTask`, `PromptOutcome` | The optional prompt enhancer behind `prompt_enhance`: its profiles, and its rewrite on a backbone the host routes as `.llm`. The normalizer decides when to call it and what to report. |
| `Adapters`, `PromptEnhancement`, `Creative`, `Residency` | Their public helpers: enabled-set keys, licences and notes for the console, the creative upscale's models and memory gate. |

A host serving `image.decompose` registers a card with `capabilities: [.layerDecompose]`, `maxLayerCount` and
`producesComposite`; takes `ModelWork.inputs["image"]`, `params["prompt"]` (the layer plan, when there is one),
`params["layerCount"]` (when the request or its plan states one), `params["resolution"]` (512 at draft) and `seed`; and
returns `.layers(layers, composite:)`, front-most first.

Hosts throw `MESError` when the MES code matters (`policy_unmet`, `no_capacity`, `out_of_limits`, `model_unavailable`,
`unsupported_parameter`). Any other error reaches the client as `engine_error`.

## Building

```bash
swift build
swift test
swift package show-dependencies
```

The tests serve the normalizer over a fake host with MESEngineKit and run MES's conformance suite against it, BASE and
IMAGE. The dependencies are media-engine-spec (`MESCore`, `MESEngineCore`) and, since 0.3.0, EraseKit's `EraseFill`
product. macOS 26, Swift 6.2.

**The fill route's pixel steps come from EraseFill** (0.3.0, AB-A-0180). That covers fill and extend: the marker, the
paint guard, harmonize, the composite through the mask, the padded canvas and the seam band. EraseFill's `FillRoute` is
the one implementation the Generative Fill bake-off measured, and ForgeCore (Pixel Agency Editor) calls it too. The
normalizer's `Pixels`, `Mask` and `Box` are its `FillPixels`, `FillMask` and `FillBox`. The move was token-identical:
the normalizer's copy matched ForgeCore 0.46.0's function for function. EraseFill depends on nothing (CoreGraphics only).
Resolving the package also fetches media-bridge for EraseKit's other product, but nothing links it, and MLX stays out of
the graph.

**Opaque pictures are written as RGB PNGs** (0.3.1, AB-A-0260). Every image output used to be an RGBA PNG, opaque or
not. A PNG output with no transparent pixel now has no alpha channel (colour type 2, 8- or 16-bit as before); one with
any transparency stays RGBA (colour type 6), as Image §1.5's reapplied alpha needs. The outputs the profile defines as
RGBA stay RGBA even when opaque: `image.decompose`'s layers (§3.2, IMAGE-014) and `image.matte`'s `extract` (§2,
IMAGE-004). A decompose `composite` follows the general rule. Pixels are unchanged, but the bytes (and hashes) of
opaque outputs change. That reaches every engine linking the normalizer, so pixel-agency-image-engine and Pixel Agency
Desktop's built-in engine are affected too. JPEG and TIFF outputs, masks (8-bit grey already) and the PNGs handed to
model packages are written as before.

**`image.matte` cuts out one subject** (0.4.0, AB-A-0292; Image §3.3, MES RFC 0011, media-engine-spec ≥ 0.15.0). A
request's `subject` is a box around the thing or points on and off it, in shares of the upright picture. The matting
model runs as before. Then a segmenter runs on the box (as `box: [x0, y0, x1, y1]` in source pixels, the engine
contract's box prompt) or on the points (`points` and `pointLabels`, as `image.segment` sends them), and the matte is
kept where the segmenter's mask is: their product, so soft edges survive inside the subject and everything outside it
is black. `mask` and `extract` then cover the subject alone.
- The segmenter is `image.segment`'s preferred model that the host has, offered and routable by default: SAM 2.1
  (`sam21-segment`), then EdgeTAM. It is reported in `provenance.helpers` with the role `subject`, and its licence is
  held to the request's policy (422 `policy_unmet` otherwise). `effective.subject` is the subject used, and
  `effective.model_params` names the segmenter and gives its score.
- The matte's offers list `supports.subject: ["box", "points"]`, and the descriptor has the `subject` parameter, only
  while the host has such a segmenter. Without one the operation is exactly as it was, and a `subject` is refused with
  422 `unsupported_parameter`.
- A subject that selects nothing the matte covers gives an empty mask and the warning `nothing_found`.
- A segmenter score under 0.05 warns `nothing_found` too, whatever is left in the mask (0.5.2, AB-A-0349): SAM 2.1
  scored 0.005 for a loose box round a flat disc and returned none of the disc, and the job used to succeed with no
  warning. On Gaea's seven runs every hit scored 0.32 or more. It is a warning, not a refusal: the mask and
  `segmenter_score` are unchanged. The line is `RunPlan.subjectScoreFloor`, measured on SAM 2.1 only.
- Without `subject` nothing changes: one model run, the same bytes.

Measured here on the fake host only (IMAGE-020 and IMAGE-021 pass, with a box and with points). Not run in this
repository: real models. Gaea checks it with the Forge pack on mlx-3d's two hard pictures (AB-A-0292).

**The enhancer decides about an edit** (0.5.0, AB-A-0303). `RunPlan.rewrite` used to report `needs_vision` for every
`image.edit` before asking the enhancer. Now `PromptEnhancing.skip` is asked with `task: .imageEdit`, like a prompt.
- A profile whose rewriter would have to see the image answers `.needsVision`, and the instruction goes as typed, as
  before. Under `prompt_enhance: on` the `prompt_enhance_ignored` warning names that profile (0.5.1: also for a
  profile that answers `.noInstruction` for an edit).
- A profile that rewrites an instruction from its words alone (prompt-enhance-kit 0.8.0's `fibo2`, for Bria Fibo 2.0)
  answers nil, and `enhance` is called with `task: .imageEdit`. The rewrite is `effective.instruction`, with
  `prompt_rewritten`, the backbone in `provenance.helpers`, and `model_params.prompt_enhancement.outcome: enhanced`.
  The backbone runs before the edit model loads, as on generate. An edit never takes its size from a rewrite.
- `image.edit` declares `prompt_enhance`, and such a model's offer has a note, while the backbone of a profile that
  rewrites edits is on (`PromptEnhancing.rewritesEdits(forModel:)`, a probe of `skip`). Other hosts' descriptors are
  unchanged.
- **For hosts:** the normalizer no longer stops edits itself, so an enhancer's `skip` must answer `.needsVision` for
  an edit it can't rewrite. One that answers nil has `enhance` called.
- `image.enhance_prompt` still previews `image.generate` only.

**Fill and extend through an edit model's own mask** (0.5.0, AB-A-0299). A host sets `ModelCard.maskedEdit` on an
`imageEdit` model trained to repaint a masked region (Bria Fibo 2.0). When `image.fill` or `image.extend` runs on such
a model:
- No magenta marker is drawn. `ModelWork.inputs["images"]` is the picture as it is (extend: the padded canvas), and
  `inputs["mask"]` is one image at the same size, white where the model repaints.
- The instruction (`params["prompt"]`) is the request's prompt as typed. Without a prompt a fill sends "Fill the masked
  area so it blends seamlessly…", and an extend sends "Continue the scene seamlessly into the masked area[, showing
  <prompt>]…". It isn't passed through prompt enhancement (fill and extend have no `prompt_enhance`).
- The result is resized to the canvas, harmonized and composited through the request's mask as before, and an extend's
  seam is still bridged by LaMa. `effective.model_params.masked_edit` is true.
- With no marker to look for, a result is unusable when its aspect ratio is more than 2% off both the size asked for
  (`ModelWork.width` and `height`, the canvas fitted to the model's envelope) and the canvas's own (`framing`: the model cropped, so its pixels don't line up with the mask), when a fill's region comes back as it was
  (`unchanged`: mean change under 1 of 255), or when an extend leaves a new side dark (`dark`). It is retried once with
  the next seed, then LaMa fills, with `model_fallback` saying which.
- A model without the fact runs exactly as before. `image.erase` is unchanged.

Both measured here on the fake host only (19 tests since 0.5.2; 0.5.1 also runs the conformance suite over a host with both). Not run in this repository: real models. Gaea checks them with
Fibo 2.0 (AB-T-0496, AB-A-0299).

**A result says what painted, and an offer says whether it uses the prompt** (0.6.0; AB-A-0357, AB-A-0358, AB-A-0359;
MES RFC 0012, media-engine-spec ≥ 0.17.0).
- **A fallback names the inpainter as the result's model.** When an edit model leaves its region unusable twice on
  `image.fill`, `image.extend` or `image.erase`, the inpainter fills it, as before. `RunOutput.producedBy` now names
  the inpainter, so `provenance.model` is the inpainter and `provenance.substituted_for` is the chosen model.
  `plan.model` still names the chosen one. No seed is reported. The job warns `model_fallback` and does not also warn
  `prompt_ignored`.
- **The inpainter that bridges an extend's seam is a helper**, with the role `seam`.
- **The inpainter is under the request's policy in both places.** A fallback it can't serve fails `policy_unmet`. A
  seam it can't bridge is left out with `helper_skipped_by_policy`, and the border stays as the edit model painted it.
- **Every `image.fill` and `image.extend` offer states `supports.prompt`:** `true` for a model with the `imageEdit`
  capability, `false` for an inpainter. That is the test `RunPlan.generative` routes by. A host with no edit model
  therefore has no offer that says `true`.
- **Quant and port licence** are the host's to report: it sets `RunOutput.quants` and `.portLicenses` by model id on
  the output the normalizer returns, as Gaea does `revisions`. The normalizer sets neither.
- `effective.model_params.fallback` and `.seam` are unchanged.

Measured on the fake host only (23 tests, 19 before; the conformance suite's IMAGE-022 and BASE-020 among them). Not
run in this repository: real models, and Gaea's own filtering of offers by memory budget.

## Licence

Apache-2.0. See [LICENSE](LICENSE).
