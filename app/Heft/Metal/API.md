# HeftMap — renderer interface for the macOS app

`app/Heft/Metal/` is a local Swift package named **HeftMap** (macOS 14+). Add it to the
app target as a local package dependency and link the `HeftMap` library. Exclude this
folder from the app target's own sources if the target uses a synchronized `app/Heft`
folder. HeftMap does **not** depend on HeftKit. The app passes the layout bytes through
unchanged.

Products:

| Product | Use |
| --- | --- |
| `HeftMap` | Renderer, input, accessibility, SwiftUI canvas. Ship in the app. |
| `HeftMapFixtures` | Deterministic synthetic layouts (previews, tests). Do not ship. |
| `heft-map-demo` | `swift run heft-map-demo` opens the fixture map in a window. |

All public types are `@MainActor` unless they are plain values (values are `Sendable`).

## Wiring it up

```swift
import HeftMap

@MainActor final class MapModel: ObservableObject {
    let map = MapController()          // one per window; owns the MTKView + renderer

    init() {
        map.labelProvider = { [weak self] nodeID in self?.label(for: nodeID) }
        map.onActivate    = { [weak self] hit in self?.drillIn(hit) }   // click / Return
        map.onNavigateUp  = { [weak self] in self?.goUp() }             // Esc / ⌘↑ / Delete
        map.onContextAction = { [weak self] action, hit in self?.perform(action, hit) }
    }

    func show(_ snapshot: HeftSnapshot, focus: UInt32, size: CGSize,
              transition: MapTransition) throws {
        let buffer = try snapshot.layout(nodeID: focus, width: Float(size.width),
                                         height: Float(size.height), maxBoxes: 20_000,
                                         minimumPixelArea: 4)
        let layout = try MapLayout(geometry: buffer.geometry, colors: buffer.colors,
                                   nodeIDs: buffer.nodeIDs,
                                   aspectRatio: Float(size.width / size.height))
        map.setLayout(layout, transition: transition)
    }
}

// In SwiftUI:
HeftMapCanvas(controller: model.map)      // NSViewRepresentable; hover tooltip included
```

If `MapController.isMetalAvailable == false` (no GPU, broken VM), `HeftMapCanvas`
shows a short message and the app must show its list fallback instead.

## Layout input (from `HeftSnapshot.layout`)

```swift
public struct MapLayout: Sendable, Equatable {
    public static let otherNodeID: UInt32 = .max        // merged "other (N items)" box
    public init(geometry: Data, colors: Data, nodeIDs: Data, aspectRatio: Float) throws // MapLayoutError
    public init(boxes: [MapBox], aspectRatio: Float) throws
    public static let empty: MapLayout
    public var count: Int { get }
    public var aspectRatio: Float { get }               // width ÷ height passed to layout()
    public func box(at index: Int) -> MapBox
    public func index(ofNode nodeID: UInt32) -> Int?
}
public struct MapBox: Sendable, Equatable {
    public var x, y, width, depth, height: Float         // footprint normalized to 0…1
    public var category: MapCategory
    public var nodeID: UInt32
}
```

Expectations the core layout must meet (validated; violations throw):

- `geometry` = 5 little-endian `Float32` per box: `x, y, width, depth, height`. `x, y,
  width, depth` are normalized to the layout rectangle (0…1, origin top-left like a 2D
  treemap: `y` grows down the screen in flat mode and toward the viewer in 3D).
  `height` is the chosen metric normalized to 0…1 (values outside are clamped).
- Footprints must not overlap. Boxes are drawn standing on the ground plane, so emit only
  the boxes to show (leaves of the visible depth), not their containing parents.
  Bake group padding into the rectangles if you want sibling groups visually separated;
  the renderer adds its own hairline gap of ≤ 0.15 % of the layout per box.
- `colors` = 1 `UInt32` category per box, using `MapCategory` raw values below.
  Unknown values render as `.personal`.
- `nodeIDs` = 1 `UInt32` per box; `UInt32.max` marks a merged “other” box (not drillable,
  hover label comes from `labelProvider(UInt32.max)` if provided).

```swift
public enum MapCategory: UInt32, CaseIterable, Sendable {
    case safe = 0        // rule match, Ready           — mint, solid, brightest
    case careful = 1     // NeedsExtraConfirm or Locked — amber, diagonal stripes
    case personal = 2    // yours / unknown, view-only  — fog grey, solid
    case system = 3      // system paths, view-only     — slate, solid, darker
    case cloud = 4       // dataless / in cloud         — periwinkle, dots
    case unreadable = 5  // privacy-blocked             — graphite, crosshatch
    case other = 6       // merged sub-pixel items      — grey, fine lines
}
```

Each category pairs hue with a lightness step and a top-face pattern, so it reads without
colour (deuteranopia/protanopia/tritanopia, Increase Contrast). Palettes follow the
system appearance; the map uses the dark palette by default (`MapController.appearance`).

## Controller

```swift
@MainActor public final class MapController: ObservableObject {
    public init()
    public var isMetalAvailable: Bool { get }
    public var view: NSView { get }                        // the MTKView subclass (first-responder capable)

    // Content
    public private(set) var layout: MapLayout
    public func setLayout(_ layout: MapLayout, transition: MapTransition = .none)
    @Published public var selectedNodeID: UInt32?          // keyboard focus / selection ring
    public var emphasizedNodeIDs: Set<UInt32>              // non-empty → all other boxes dim (search, "Show in map")
    public var displayMode: MapDisplayMode                 // .perspective (default) | .flat (2D treemap)
    public var appearance: MapAppearance                   // .dark (default) | .light | .system
    public var heightScale: Float                          // 0…1, default 0.22 (world units, layout depth = 1)

    // Camera
    public func resetCamera(animated: Bool = true)
    public func frame(nodeID: UInt32, animated: Bool = true)   // fly to / zoom on one box

    // App-supplied content and callbacks (all optional)
    public var labelProvider: ((UInt32) -> MapNodeLabel?)?   // tooltip + VoiceOver text
    public var onActivate: ((MapHit) -> Void)?               // click or Return: drill in / open
    public var onNavigateUp: (() -> Void)?                   // Esc, ⌘↑, Delete
    public var onHover: ((MapHit?) -> Void)?
    public var onSelectionChange: ((MapHit?) -> Void)?
    public var onContextAction: ((MapContextAction, MapHit) -> Void)?
    public var contextActions: [MapContextAction]            // default: all cases below

    // Testing / screenshots (offscreen, no window needed)
    public func renderImage(size: CGSize, scale: CGFloat = 2) -> CGImage?
    public func hitTest(_ pointInView: CGPoint) -> MapHit?
}

public enum MapTransition: Sendable, Equatable {
    case none
    case diveIn(from: CGRect)     // new layout grows out of this normalized rect of the old layout
    case riseOut(to: CGRect)      // new (parent) layout shrinks so the old view lands in this rect
}
public enum MapDisplayMode: Sendable { case perspective, flat }
public enum MapAppearance: Sendable { case dark, light, system }
public struct MapHit: Sendable, Equatable {
    public let index: Int                 // box index in the current layout
    public let nodeID: UInt32             // UInt32.max for "other"
    public let box: MapBox
    public let pointInView: CGPoint?      // nil for keyboard-originated hits
}
public struct MapNodeLabel: Sendable {
    public init(title: String, detail: String? = nil, accessibilityDescription: String? = nil)
}
public enum MapContextAction: String, CaseIterable, Sendable {
    case revealInFinder, copyPath, explain, addToIgnoreList, showInCleanup
}
```

Drill-in flow: on `onActivate(hit)`, if the node is a directory, fetch its layout and call
`setLayout(new, transition: .diveIn(from: hit.box.rect))`. On `onNavigateUp`, fetch the
parent's layout and call `setLayout(parent, transition: .riseOut(to: rectOfOldFocusInParent))`.
The app owns breadcrumbs, focus history, list fallback, and search; it passes search
results through `emphasizedNodeIDs` and `selectedNodeID`.

## Input & accessibility (handled inside HeftMap)

| Input | Effect |
| --- | --- |
| Click | `onActivate` (picking is exact: GPU ID pass under the cursor) |
| Drag / ⌥-drag / two-finger scroll | Orbit / pan / pan (flat mode: drag pans) |
| Pinch, mouse wheel, `+` `-` | Zoom · rotate gesture: yaw |
| Right-click, ⇧F10, VoiceOver “show menu” | Context menu built from `contextActions` |
| ← → ↑ ↓ | Move selection to the nearest box in that screen direction |
| Tab / ⇧Tab, Home | Move focus to the next / previous control, select the largest box |
| Return | `onActivate` for the selection |
| Esc, ⌘↑, Delete | `onNavigateUp` |
| ⌥ + arrows, ⇧ + arrows, `0` | Orbit, pan, reset camera |

- VoiceOver: the view is an `AXLayoutArea` named “Disk map”; the selected box and the
  largest 64 boxes are exposed as `AXLayoutItem` children with frames and the
  `labelProvider` text. Selection changes post focus notifications.
- Reduce Motion: transitions and camera moves cut instantly.
- Increase Contrast: thicker edges, stronger patterns.
- The view redraws only on change (`isPaused` between animations), so it costs no GPU at idle.

## Verification

```sh
cd app/Heft/Metal
mkdir -p ../../../target/swift-tmp && export TMPDIR="$PWD/../../../target/swift-tmp/"
swift test                                   # 11 tests: layout, navigation, picking, keyboard/AX, snapshots, perf
HEFT_RECORD_SNAPSHOTS=1 swift test --filter snapshot   # re-record reference PNGs after intended visual changes
swift run -c release heft-map-demo --png /tmp/map.png [--flat] [--light]
```

- Screenshot fixtures: `Tests/HeftMapTests/Snapshots/{dark,light,flat,emphasis}.png` (800×500, fixture
  `MapFixture.developerWorkspace()`, 1,187 boxes); each run also writes the actual renders to
  `.build/heft-map-snapshots/`. Comparison tolerance: mean channel diff < 2/255, < 1 % strongly differing pixels.
- Picking: the flat-mode test checks every box ≥ 4 px against its CPU-projected rectangle (centre, the
  first pixel inside each edge, and the first pixel outside), with 1/64 px allowance for GPU subpixel snapping.
- Measured on Apple M1 (2026-12-03): 20,000 boxes at 2560×1600 with 4× MSAA, camera orbiting —
  **GPU 2.72 ms median, 2.79 ms p95 per frame**; pick under cursor **0.7–1.0 ms** wall time.
  This is offscreen GPU time, not an Instruments capture of the live window.
