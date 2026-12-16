import CoreGraphics
import Foundation
import Metal
import simd

/// One source image composited into a region of a wide-canvas atlas texture.
/// Destination coordinates are in atlas pixels from the top-left.
public struct CanvasTile {
    public let sourceProvider: () -> MTLTexture?
    public let destX: Int
    public let destY: Int
    public let destWidth: Int
    public let destHeight: Int
    public init(sourceProvider: @escaping () -> MTLTexture?,
                destX: Int, destY: Int, destWidth: Int, destHeight: Int) {
        self.sourceProvider = sourceProvider
        self.destX = destX
        self.destY = destY
        self.destWidth = destWidth
        self.destHeight = destHeight
    }
}

/// One screen placed in the AR scene, centred at (yaw, pitch) and bent onto a
/// (optionally doubly-)curved surface in front of the viewer.
/// Shared-surface "wall" geometry (flat wall and sphere wall), used by the renderer and by gaze
/// hit-testing so the cursor lands where the screens are actually drawn.
///
/// Wall coordinates (x, y) are metres on the flat wall plane z = -distance (x right, y up).
/// Sphere wall: radius R = distance / strength, centred on the forward axis so the sphere touches
/// the flat wall straight ahead; wall coordinates map to it by arc length (x → azimuth, y →
/// elevation), so screen sizes and the gaps between them are preserved, and the middle reads flat
/// while the edges wrap toward the viewer. strength 1 = sphere centred on the eye.
public enum WallGeometry {
    /// Where a screen's yaw/pitch line of sight meets the wall plane.
    public static func centre(yaw: Float, pitch: Float, distance: Float) -> SIMD2<Float> {
        let qYaw = simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0))
        let qPitch = simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0))
        let dir = qYaw.act(qPitch.act(SIMD3<Float>(0, 0, -1)))
        let p = dir * (distance / max(0.05, -dir.z))
        return SIMD2(p.x, p.y)
    }

    /// World point for wall coordinates. A non-zero `corner` (radians) folds the wall down a
    /// vertical crease straight ahead instead; each half stays flat. Positive = inside room corner
    /// (outer edges turn toward the viewer); negative = outside corner (like the corner of a
    /// building: crease nearest, each half angling away). Lengths along the wall are preserved.
    public static func point(_ w: SIMD2<Float>, distance: Float, strength: Float,
                             corner: Float = 0) -> SIMD3<Float> {
        if abs(corner) > 0.0001 {
            return SIMD3(w.x * cosf(corner), w.y, -distance + abs(w.x) * sinf(corner))
        }
        guard strength > 0.001 else { return SIMD3(w.x, w.y, -distance) }
        let R = distance / min(1, strength)
        let c = SIMD3<Float>(0, 0, R - distance)          // sphere centre (at/behind the eye)
        let phi = w.x / R, theta = w.y / R
        return c + R * SIMD3(sinf(phi) * cosf(theta), sinf(theta), -cosf(phi) * cosf(theta))
    }

    /// Wall coordinates where a ray from the eye along `gaze` hits the surface (nil if it misses).
    public static func hit(gaze: SIMD3<Float>, distance: Float, strength: Float,
                           corner: Float = 0) -> SIMD2<Float>? {
        let g = simd_normalize(gaze)
        if abs(corner) > 0.0001 {
            // Half-plane on the gaze's side: P = (s·t·cos a, y, −d + t·sin a), t ≥ 0.
            let s: Float = g.x < 0 ? -1 : 1
            let denom = g.z - s * g.x * tanf(corner)
            guard denom < -1e-5 else { return nil }
            let k = -distance / denom
            return SIMD2(g.x * k / cosf(corner), g.y * k)
        }
        guard strength > 0.001 else {
            guard g.z < -1e-4 else { return nil }
            let p = g * (distance / -g.z)
            return SIMD2(p.x, p.y)
        }
        let R = distance / min(1, strength)
        let c = SIMD3<Float>(0, 0, R - distance)
        // |t·g − c|² = R²  →  t² − 2t(g·c) + |c|² − R² = 0; the eye is inside, take the + root.
        let b = simd_dot(g, c)
        let disc = b * b - (simd_dot(c, c) - R * R)
        guard disc >= 0 else { return nil }
        let t = b + disc.squareRoot()
        guard t > 0 else { return nil }
        let rel = (g * t - c) / R
        let theta = asinf(max(-1, min(1, rel.y)))
        let phi = atan2f(rel.x, -rel.z)
        return SIMD2(phi * R, theta * R)
    }
}

public struct SceneScreen: Identifiable {
    public let id: UUID
    public var yaw: Float           // radians, negative = left
    public var pitch: Float         // radians
    public var distance: Float      // meters
    public var widthMeters: Float   // apparent width at `distance`
    public var aspect: Float        // width / height of content
    public var curveH: Float        // horizontal curve amount, 0 = flat
    /// When set, the screen curves to follow the natural sphere around the eye
    /// (radius = distance), so the surface is equidistant and matches the space.
    public var autoCurveH: Bool
    /// Head-locked: render without head rotation so it stays fixed in the field of view.
    public var headLocked: Bool
    /// When true, the screen is a segment of one shared cylinder centred on the eye (yaw is
    /// baked into the arc angle), so several screens at the same distance tile into a single
    /// continuous curved surface instead of each curving around its own centre.
    public var cylindrical: Bool
    /// Flat wall: the screen lies in the forward-facing plane at `distance` (no rotation toward
    /// the viewer), centred where the yaw/pitch line of sight meets that plane. Curve is ignored.
    public var flatWall: Bool = false
    /// With `flatWall`: bend the shared wall onto a sphere section (see WallGeometry). 0 = flat.
    public var sphereStrength: Float = 0
    /// With `flatWall`: fold the shared wall into an inside corner (radians per half). 0 = none.
    public var cornerAngle: Float = 0
    public var textureProvider: () -> MTLTexture?

    /// Wide-canvas atlas: when `canvasTiles` is non-empty this screen is a single merged
    /// surface. The renderer composites each tile's live source into one atlas texture of
    /// `canvasPixelWidth × canvasPixelHeight`, then samples that atlas across this one
    /// curved mesh — so the whole canvas bends as a single image with no per-screen gaps.
    public var canvasPixelWidth: Int = 0
    public var canvasPixelHeight: Int = 0
    public var canvasTiles: [CanvasTile] = []
    public var isCanvas: Bool { !canvasTiles.isEmpty }

    /// Optional corner label (the screen's name), shown top-left when labels are toggled on (⌃⌥L).
    /// The renderer rasterises `labelImage` to a texture (cached by `labelText`) and places it with
    /// `labelQuad`. For a merged canvas, the per-tile labels live in `tileLabels` instead.
    public var labelText: String?
    public var labelImage: CGImage?

    /// When set (transparent-background screens), a faint dot grid can be drawn over this screen as
    /// a boundary reference while dragging windows. Value = (widthPx, heightPx) / 100 → dot spacing.
    public var dotGridCells: SIMD2<Float>?

    /// One label per original screen merged into a wide canvas, anchored at the tile's top-left in
    /// atlas UV (so its world position is computed from the canvas surface, not a separate screen).
    public struct TileLabel {
        public let u: Float        // atlas UV of the tile's top-left (0…1)
        public let v: Float
        public let text: String
        public let image: CGImage
        public init(u: Float, v: Float, text: String, image: CGImage) {
            self.u = u; self.v = v; self.text = text; self.image = image
        }
    }
    public var tileLabels: [TileLabel] = []

    public init(id: UUID, yaw: Float, pitch: Float, distance: Float, widthMeters: Float,
                aspect: Float, curveH: Float, autoCurveH: Bool, headLocked: Bool = false,
                cylindrical: Bool = false,
                textureProvider: @escaping () -> MTLTexture?) {
        self.id = id
        self.yaw = yaw
        self.pitch = pitch
        self.distance = distance
        self.widthMeters = widthMeters
        self.aspect = aspect
        self.curveH = max(0, min(5, curveH))
        self.autoCurveH = autoCurveH
        self.headLocked = headLocked
        self.cylindrical = cylindrical
        self.textureProvider = textureProvider
    }

    /// Build a wide-canvas merged surface: one horizontally-curved, vertically-flat mesh
    /// centred at (yaw, pitch) that samples a composited atlas of the given pixel size.
    public init(canvasID: UUID, yaw: Float, pitch: Float, distance: Float, widthMeters: Float,
                aspect: Float, canvasPixelWidth: Int, canvasPixelHeight: Int, tiles: [CanvasTile]) {
        self.id = canvasID
        self.yaw = yaw
        self.pitch = pitch
        self.distance = distance
        self.widthMeters = widthMeters
        self.aspect = aspect
        self.curveH = 0
        self.autoCurveH = true       // follow the natural sphere arc horizontally
        self.headLocked = false
        self.cylindrical = false
        self.canvasPixelWidth = canvasPixelWidth
        self.canvasPixelHeight = canvasPixelHeight
        self.canvasTiles = tiles
        self.textureProvider = { nil }   // the renderer supplies the atlas instead
    }

    struct Vertex {
        var position: SIMD3<Float>
        var uv: SIMD2<Float>
    }

    /// Arc (radians) per unit of manual curve amount; amount 5 ≈ 150° wrap.
    private static let arcPerUnit: Float = 30 * .pi / 180

    private var height: Float { widthMeters / aspect }

    /// Total horizontal / vertical subtended angles (radians).
    private var angles: (x: Float, y: Float) {
        if flatWall && !cylindrical && !isCanvas {
            // Only used to pick tessellation density: a sphere wall needs a mesh, a flat one a quad.
            // A corner fold needs columns so a screen straddling the crease bends with it.
            if abs(cornerAngle) > 0.0001 { return (0.01, 0) }
            guard sphereStrength > 0.001 else { return (0, 0) }
            return (widthMeters * sphereStrength / distance, height * sphereStrength / distance)
        }
        // Horizontal curve only: auto = natural sphere arc (width / distance, so closer
        // screens curve more); manual = curve amount × arc-per-unit. Vertical stays flat.
        // Cylindrical (unified canvas) always follows the natural arc on the shared cylinder.
        let x = (cylindrical || autoCurveH) ? widthMeters / distance : curveH * Self.arcPerUnit
        return (x, 0)
    }

    func vertices() -> [Vertex] {
        let (thetaX, thetaY) = angles
        let segX = thetaX > 0.001 ? max(8, Int(widthMeters * 16)) : 1
        // The wide canvas keeps a flat vertical surface but places each row at its true elevation
        // angle (see `point`), so it needs several vertical segments to follow that tan spacing.
        let segY = thetaY > 0.001 ? max(6, Int(height * 16)) : (isCanvas ? max(8, Int(height * 8)) : 1)

        var verts: [Vertex] = []
        verts.reserveCapacity(segX * segY * 6)
        for ix in 0..<segX {
            let u0 = Float(ix) / Float(segX), u1 = Float(ix + 1) / Float(segX)
            for iy in 0..<segY {
                let v0 = Float(iy) / Float(segY), v1 = Float(iy + 1) / Float(segY)
                let p00 = point(u: u0, v: v0, thetaX: thetaX, thetaY: thetaY)
                let p10 = point(u: u1, v: v0, thetaX: thetaX, thetaY: thetaY)
                let p01 = point(u: u0, v: v1, thetaX: thetaX, thetaY: thetaY)
                let p11 = point(u: u1, v: v1, thetaX: thetaX, thetaY: thetaY)
                verts.append(Vertex(position: p00, uv: SIMD2(u0, v0)))
                verts.append(Vertex(position: p10, uv: SIMD2(u1, v0)))
                verts.append(Vertex(position: p01, uv: SIMD2(u0, v1)))
                verts.append(Vertex(position: p10, uv: SIMD2(u1, v0)))
                verts.append(Vertex(position: p11, uv: SIMD2(u1, v1)))
                verts.append(Vertex(position: p01, uv: SIMD2(u0, v1)))
            }
        }
        return verts
    }

    /// Surface point at (u, v) ∈ [0,1] (v: top→bottom). Each axis is bent onto a
    /// cylinder whose arc length equals the screen's width/height (so curving never
    /// resizes the screen); the two bends compose into a doubly-curved patch that,
    /// when thetaX == thetaY, approximates the natural sphere around the eye.
    private func point(u: Float, v: Float, thetaX: Float, thetaY: Float) -> SIMD3<Float> {
        // Wide canvas: a section of a sphere of radius `distance` centred on the eye. Each pixel
        // maps to its ABSOLUTE azimuth/elevation (φ = 0, θ = 0 is straight ahead — the FOV
        // centre), so the whole canvas curves around the viewer's forward direction rather than
        // around its own image centre. `yaw`/`pitch` carry the canvas centre direction, and
        // width/height ÷ distance are the total azimuth/elevation arcs.
        if isCanvas {
            let R = distance
            let arcX = widthMeters / distance
            let arcY = height / distance
            let phi = -yaw + (u - 0.5) * arcX        // absolute azimuth, 0 = FOV forward
            let theta = pitch + (0.5 - v) * arcY     // absolute elevation, 0 = FOV forward
            // Horizontal wraps on an eye-centred cylinder (vertical axis through the eye), so the
            // curve is referenced to the FOV centre. Vertical stays a straight column with natural
            // perspective: y = R·tan(elevation) keeps each row at its true angle while letting
            // top/bottom recede — so the vertical curve is actually visible in the mono render.
            return SIMD3(R * sinf(phi), R * tanf(theta), -R * cosf(phi))
        }

        // Unified cylinder: every screen lies on one cylinder of radius `distance` centred at
        // the eye, with yaw baked into the absolute arc angle, so adjacent screens form a
        // single continuous curve. Vertical stays flat; pitch tilts the segment.
        if cylindrical {
            let R = distance
            // Absolute angle on the shared cylinder. Matches the non-cylindrical path's
            // effective angle (arc − yaw from the +Y rotation), so left/right isn't mirrored.
            let phi = (u - 0.5) * thetaX - yaw
            let yLocal = (0.5 - v) * height
            let local = SIMD3(R * sinf(phi), yLocal, -R * cosf(phi))
            return simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0)).act(local)
        }

        if flatWall {
            // Lay the screen, unrotated, on the shared wall: centred where its yaw/pitch line of
            // sight meets the wall plane, then (sphere wall) bent onto the sphere section.
            let c = WallGeometry.centre(yaw: yaw, pitch: pitch, distance: distance)
            let w = c + SIMD2((u - 0.5) * widthMeters, (0.5 - v) * height)
            return WallGeometry.point(w, distance: distance, strength: sphereStrength, corner: cornerAngle)
        }

        var x: Float, y: Float
        var zDev: Float = 0 // forward deviation from the flat plane at -distance

        if thetaX > 0.001 {
            let rX = widthMeters / thetaX
            let ax = (u - 0.5) * thetaX
            x = sinf(ax) * rX
            zDev += rX * (1 - cosf(ax))
        } else {
            x = (u - 0.5) * widthMeters
        }

        if thetaY > 0.001 {
            let rY = height / thetaY
            let ay = (0.5 - v) * thetaY
            y = sinf(ay) * rY
            zDev += rY * (1 - cosf(ay))
        } else {
            y = (0.5 - v) * height
        }

        let local = SIMD3(x, y, -distance + zDev)
        let qYaw = simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0))
        let qPitch = simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0))
        return qYaw.act(qPitch.act(local))
    }

    /// World-space quad (6 vertices, 2 triangles) for a top-left corner label sized to the given
    /// image aspect, anchored just inside the screen's top-left and lying in the screen's plane.
    /// Returns nil for merged canvas screens (use `canvasLabelQuad` per tile there).
    func labelQuad(imageAspect aspect: Float) -> [Vertex]? {
        guard !isCanvas else { return nil }
        let (thetaX, thetaY) = angles
        let corner = point(u: 0, v: 0, thetaX: thetaX, thetaY: thetaY) // exact top-left
        // Orient the label using the screen's placement rotation (exact for flat screens; a close
        // approximation near the corner of curved ones).
        let rot = flatWall ? simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
            : simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)) * simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0))
        let right = rot.act(SIMD3<Float>(1, 0, 0))
        let up = rot.act(SIMD3<Float>(0, 1, 0))
        let lh = max(0.05, height * 0.09)          // label height: ~9% of the screen height
        return labelQuadVerts(topLeft: corner, right: right, up: up, height: lh, aspect: aspect)
    }

    /// Label quad for a tile merged into a wide canvas, placed at atlas UV (u, v) — the tile's
    /// top-left. The corner and a local right/up basis are read straight off the curved canvas
    /// surface (finite differences), so the label sits on the canvas where that screen renders.
    func canvasLabelQuad(u: Float, v: Float, imageAspect aspect: Float) -> [Vertex]? {
        guard isCanvas else { return nil }
        let tl = point(u: u, v: v, thetaX: 0, thetaY: 0)
        let du = point(u: min(1, u + 0.01), v: v, thetaX: 0, thetaY: 0) - tl
        let dv = point(u: u, v: min(1, v + 0.01), thetaX: 0, thetaY: 0) - tl
        let right = simd_normalize(du)
        let up = simd_normalize(-dv)               // v grows downward
        let lh = max(0.05, height * 0.05)          // uniform across the canvas
        return labelQuadVerts(topLeft: tl, right: right, up: up, height: lh, aspect: aspect)
    }

    /// Build the 6-vertex label quad anchored just inside `topLeft`, spanning `height`×`height*aspect`.
    private func labelQuadVerts(topLeft corner: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>,
                                height lh: Float, aspect: Float) -> [Vertex] {
        let lw = lh * aspect
        let inset = lh * 0.35                        // nudge inside the corner so it sits on-screen
        let tl = corner + right * inset - up * inset
        let p00 = tl, p10 = tl + right * lw
        let p01 = tl - up * lh, p11 = tl + right * lw - up * lh
        return [
            Vertex(position: p00, uv: SIMD2(0, 0)),
            Vertex(position: p10, uv: SIMD2(1, 0)),
            Vertex(position: p01, uv: SIMD2(0, 1)),
            Vertex(position: p10, uv: SIMD2(1, 0)),
            Vertex(position: p11, uv: SIMD2(1, 1)),
            Vertex(position: p01, uv: SIMD2(0, 1)),
        ]
    }
}
