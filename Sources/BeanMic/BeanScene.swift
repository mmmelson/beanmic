// SPDX-License-Identifier: Apache-2.0

import AppKit
@preconcurrency import SceneKit

/// 菜单顶部的立体模型：一只充电盒，右上角的低台上放着录音豆，挂带从盒子上沿伸出去。还有灯光，和各种状态下的动作。
///
/// 模型是照着实物的样子用代码搭的（圆角方形的盒子、扁圆的机身、上下两条收音孔、指示灯、侧键、挂带），
/// 不含任何官方图片或模型文件。盒面正中有实物上的那个 soundcore 标志，也是照着描的，只为把这件产品画得像。
/// 尺寸以录音豆机身半径为 1。
///
/// 没连上的时候整个模型是一色的淡灰，像一个还没上色的坯子；连上的那一刻才变成真实的颜色。
@MainActor
final class BeanScene {
    enum Look: Equatable {
        /// 没启用、蓝牙用不了：淡灰色，不动，而且更淡
        case off
        /// 正在找：淡灰色，慢慢转
        case searching
        /// 这一轮没找到，歇着等下一轮：淡灰色，轻轻晃
        case missing
        /// 找到了，正在连：淡灰色，转得快一些，指示灯闪
        case connecting
        /// 连着，待命：真实的颜色
        case ready
        /// Mac 正在用它收音：指示灯一呼一吸
        case capturing
        /// 你按侧键在录：指示灯是红的
        case recording
        /// 让给手机了，这会儿没连着：淡灰色
        case away
        /// 连着，但离得太远用不上：真实的颜色，整体淡下去
        case far

        /// 是不是连着（连着才显示真实的颜色）
        var isLive: Bool {
            switch self {
            case .ready, .capturing, .recording, .far: return true
            case .off, .searching, .missing, .connecting, .away: return false
            }
        }
    }

    let scene = SCNScene()
    let cameraNode = SCNNode()

    /// 鼠标带动的倾斜
    private let rig = SCNNode()
    /// 站姿：平时侧着一点，能看出厚度
    private let pose = SCNNode()
    /// 状态动作：转圈、摆动
    private let drift = SCNNode()
    /// 整个模型（充电盒连同录音豆）：缩放
    private let model = SCNNode()
    /// 录音豆
    private let bean = SCNNode()
    /// 充电盒那一套（盒身、盒面、标志）和它们的上一级：做应用图标时把盒子藏起来，只留录音豆
    private var shell: [SCNNode] = []
    private let assembly = SCNNode()
    private let caseMaterial = SCNMaterial()
    private let dockMaterial = SCNMaterial()
    private let bodyMaterial = SCNMaterial()
    private let keyMaterial = SCNMaterial()
    private let strapMaterial = SCNMaterial()
    private let meshMaterial = SCNMaterial()
    private let grilleMaterial = SCNMaterial()
    private let logoMaterial = SCNMaterial()
    private let ledMaterial = SCNMaterial()
    private let glowMaterial = SCNMaterial()
    private(set) var look: Look = .off
    private var dark = true
    /// 现在有多「没上色」：1 是全淡灰，0 是真实的颜色
    private var ghost: CGFloat = 1
    /// 只照录音豆机身的那道光：淡灰的时候关掉，上色的时候跟着亮起来
    private let sheen = SCNLight()
    nonisolated private static let sheenIntensity: CGFloat = 1500

    private static let restPitch: CGFloat = 0.11
    private static let restYaw: CGFloat = -0.20

    /// 镜头在模型那里能看到多高（单位同模型）。外面的视图靠它换算「一个单位是多少点」
    static let viewHeight: CGFloat = 7.5
    private static let fieldOfView: CGFloat = 17
    /// 镜头比模型中心低这么多：模型在画面里就偏上一点，脚下留出放影子的地方
    static let cameraDrop: CGFloat = 0.22

    init() {
        scene.background.contents = NSColor.clear
        scene.lightingEnvironment.contents = Self.studioEnvironment()
        scene.lightingEnvironment.intensity = 1.5

        let camera = SCNCamera()
        camera.fieldOfView = Self.fieldOfView
        camera.zNear = 1
        camera.zFar = 80
        // 缝隙和贴在一起的地方暗一点（录音豆和低台之间、挂带底下）：东西才像是放在那儿的，而不是飘着
        camera.screenSpaceAmbientOcclusionIntensity = 1.1
        camera.screenSpaceAmbientOcclusionRadius = 0.55
        camera.screenSpaceAmbientOcclusionBias = 0.03
        camera.screenSpaceAmbientOcclusionDepthThreshold = 0.4
        camera.screenSpaceAmbientOcclusionNormalThreshold = 0.3
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, -Self.cameraDrop, Self.viewHeight / (2 * tan(Self.fieldOfView * .pi / 360)))
        scene.rootNode.addChildNode(cameraNode)

        // 主光：右前上方（和实物照片里的打光一个方向）；轮廓光：左后方，把深色的边勾出来（深色菜单上全靠它）
        let key = SCNLight()
        key.type = .directional
        key.intensity = 1000
        key.color = NSColor(white: 1, alpha: 1)
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.80, 0.55, 0)
        scene.rootNode.addChildNode(keyNode)

        let rim = SCNLight()
        rim.type = .directional
        rim.intensity = 330
        rim.color = NSColor(calibratedRed: 0.86, green: 0.92, blue: 1, alpha: 1)
        let rimNode = SCNNode()
        rimNode.light = rim
        rimNode.eulerAngles = SCNVector3(-0.55, -2.45, 0)
        scene.rootNode.addChildNode(rimNode)

        // 正面再补一道弱的：盒面不至于一片死黑
        let fill = SCNLight()
        fill.type = .directional
        fill.intensity = 200
        let fillNode = SCNNode()
        fillNode.light = fill
        fillNode.eulerAngles = SCNVector3(-0.12, -0.45, 0)
        scene.rootNode.addChildNode(fillNode)

        // 只照录音豆的一道柔光，从右上方斜着来：机身右侧有一片亮面、左下暗下去，才有金属的圆润
        sheen.type = .directional
        sheen.intensity = 0
        sheen.categoryBitMask = Self.sheenMask
        let sheenNode = SCNNode()
        sheenNode.light = sheen
        sheenNode.eulerAngles = SCNVector3(-0.34, 0.66, 0)
        scene.rootNode.addChildNode(sheenNode)

        buildModel()
        pose.eulerAngles = SCNVector3(Self.restPitch, Self.restYaw, 0)
        scene.rootNode.addChildNode(rig)
        rig.addChildNode(pose)
        pose.addChildNode(drift)
        drift.addChildNode(model)
        apply(.off, animated: false)
    }

    /// 只照录音豆机身的那道光用的分组
    private static let sheenMask = 2

    // MARK: 尺寸

    /// 充电盒：边长的一半、圆角有多方（越大越方）、厚度
    nonisolated static let caseHalf: CGFloat = 2.575
    private static let caseExponent: CGFloat = 5.4
    private static let caseDepth: CGFloat = 1.20
    /// 放录音豆的那块低台，比盒面低多少
    private static let dockDrop: CGFloat = 0.40
    private static var dockTop: CGFloat { caseDepth / 2 - dockDrop }
    /// 录音豆中心相对充电盒中心的位置
    private static let beanOffset = CGPoint(x: 1.46, y: 1.38)
    /// 盒面在录音豆周围让出来的圆坑半径，和低台的两条边
    private static let wellRadius: CGFloat = 1.075
    private static let cutX: CGFloat = 1.0
    private static let seamY: CGFloat = 1.0
    /// 挂带的顶端比录音豆中心高多少
    private static let strapTop: CGFloat = 1.93
    /// 挂带伸出盒子上沿，整个模型就偏上了：往下挪这么多，上下才居中。也是充电盒中心比画面中心低多少
    static var lift: CGFloat { (beanOffset.y + strapTop - caseHalf) / 2 }

    private static let halfDepth: CGFloat = 0.44
    private static let roundness: CGFloat = 3.3

    /// 机身正面在离中心 `r` 处有多高
    private static func frontHeight(at r: CGFloat) -> CGFloat {
        halfDepth * pow(max(0, 1 - pow(r, roundness)), 1 / roundness)
    }

    /// 机身正面在离中心 `r` 处朝外倾斜的角度
    private static func frontSlope(at r: CGFloat) -> CGFloat {
        let d = 0.001
        return atan2(frontHeight(at: r - d) - frontHeight(at: r + d), 2 * d)
    }

    // MARK: 轮廓

    /// 充电盒外沿上的一点（`angle` 从正右方逆时针量）
    private static func caseEdge(_ angle: CGFloat, half: CGFloat = caseHalf) -> CGPoint {
        let c = cos(angle), s = sin(angle)
        let r = half / pow(pow(abs(c), caseExponent) + pow(abs(s), caseExponent), 1 / caseExponent)
        return CGPoint(x: r * c, y: r * s)
    }

    /// 充电盒正面看的外形，中心在原点，y 朝上
    static func caseOutline(half: CGFloat = caseHalf) -> [CGPoint] {
        stride(from: CGFloat(0), to: 2 * .pi, by: 0.008).map { caseEdge($0, half: half) }
    }

    /// 盒面的外形：整个外沿，右上角让出一块（低台）和围着录音豆的圆坑
    private static func lidOutline() -> [CGPoint] {
        func solve(_ low: CGFloat, _ high: CGFloat, _ f: (CGFloat) -> CGFloat) -> CGFloat {
            var a = low, b = high
            for _ in 0 ..< 50 {
                let m = (a + b) / 2
                if f(m) < 0 { a = m } else { b = m }
            }
            return (a + b) / 2
        }
        let b = beanOffset
        let seamAngle = solve(0, .pi / 4) { caseEdge($0).y - seamY }
        let cutAngle = solve(.pi / 4, .pi / 2) { cutX - caseEdge($0).x }
        var points: [CGPoint] = []
        func line(to end: CGPoint) {
            guard let from = points.last else { return }
            let count = max(1, Int(hypot(end.x - from.x, end.y - from.y) / 0.02))
            for i in 1 ... count {
                let t = CGFloat(i) / CGFloat(count)
                points.append(CGPoint(x: from.x + (end.x - from.x) * t, y: from.y + (end.y - from.y) * t))
            }
        }
        // 外沿：从上边的缺口逆时针一直走到右边的缺口
        let topCorner = caseEdge(cutAngle), rightCorner = caseEdge(2 * .pi + seamAngle)
        var angle = cutAngle
        while angle < 2 * .pi + seamAngle {
            points.append(caseEdge(angle))
            angle += 0.008
        }
        points.append(rightCorner)
        // 沿着低台下面那条边往左，走到圆坑
        let seamPhase = asin((seamY - b.y) / wellRadius)
        let seamEnd = CGPoint(x: b.x + wellRadius * cos(seamPhase), y: seamY)
        line(to: seamEnd)
        // 绕着录音豆顺时针走大半圈
        let cutPhase = acos((cutX - b.x) / wellRadius) - 2 * .pi
        var phase = seamPhase - 0.02
        while phase > cutPhase {
            points.append(CGPoint(x: b.x + wellRadius * cos(phase), y: b.y + wellRadius * sin(phase)))
            phase -= 0.02
        }
        let cutStart = CGPoint(x: cutX, y: b.y + wellRadius * sin(cutPhase))
        points.append(cutStart)
        // 再往上回到盒子上沿
        line(to: topCorner)
        points.removeLast()
        return rounded(points, near: [topCorner, rightCorner, seamEnd, cutStart], radius: 0.30)
    }

    /// 把几处尖角磨圆（模具做出来的东西没有真正的尖角）
    private static func rounded(_ points: [CGPoint], near corners: [CGPoint], radius: CGFloat) -> [CGPoint] {
        let weights = points.map { p -> CGFloat in
            let d = corners.map { hypot(p.x - $0.x, p.y - $0.y) }.min() ?? .infinity
            let t = max(0, 1 - d / radius)
            return t * t * (3 - 2 * t)
        }
        var result = points
        let n = points.count
        for _ in 0 ..< 260 {
            var next = result
            for i in 0 ..< n where weights[i] > 0 {
                let a = result[(i + n - 1) % n], c = result[(i + 1) % n]
                next[i].x += ((a.x + c.x) / 2 - result[i].x) * 0.5 * weights[i]
                next[i].y += ((a.y + c.y) / 2 - result[i].y) * 0.5 * weights[i]
            }
            result = next
        }
        return result
    }

    /// 一块有厚度的板：外形是一圈闭合的点（逆时针），正面、背面的棱边各磨成四分之一圆。
    ///
    /// 侧壁和圆棱是逐点算出来的网格，法线顺着外形走，所以边缘是光滑的（系统自带的挤出加倒角，
    /// 遇到这种不规则的外形会在棱边上冒出一根根小毛刺）。平的那两面交给系统去铺。
    private static func slab(_ outline: [CGPoint], back: CGFloat, front: CGFloat, backRadius: CGFloat, frontRadius: CGFloat,
                             side: SCNMaterial, frontFace: SCNMaterial, backFace: SCNMaterial?) -> SCNNode {
        let n = outline.count
        // 每个点上朝外的方向
        let normals: [CGPoint] = (0 ..< n).map { i in
            let a = outline[(i + n - 1) % n], b = outline[(i + 1) % n]
            let dx = b.x - a.x, dy = b.y - a.y, length = max(hypot(dx, dy), 1e-9)
            return CGPoint(x: dy / length, y: -dx / length)
        }
        // 从背面到正面的一圈圈：(往里收多少, 高度, 法线朝外的分量, 法线朝前的分量)
        var rings: [(inset: CGFloat, z: CGFloat, out: CGFloat, forward: CGFloat)] = []
        let steps = 7
        if backRadius > 0 {
            for k in 0 ... steps {
                let a = CGFloat(k) / CGFloat(steps) * .pi / 2
                rings.append((backRadius * (1 - sin(a)), back + backRadius * (1 - cos(a)), sin(a), -cos(a)))
            }
        } else {
            rings.append((0, back, 1, 0))
        }
        if frontRadius > 0 {
            for k in 0 ... steps {
                let a = CGFloat(k) / CGFloat(steps) * .pi / 2
                rings.append((frontRadius * (1 - cos(a)), front - frontRadius * (1 - sin(a)), cos(a), sin(a)))
            }
        } else {
            rings.append((0, front, 1, 0))
        }
        var positions: [Float] = [], shading: [Float] = []
        for ring in rings {
            for i in 0 ..< n {
                let p = outline[i], o = normals[i]
                positions += [Float(p.x - o.x * ring.inset), Float(p.y - o.y * ring.inset), Float(ring.z)]
                shading += [Float(o.x * ring.out), Float(o.y * ring.out), Float(ring.forward)]
            }
        }
        var indices: [UInt32] = []
        for j in 0 ..< rings.count - 1 {
            for i in 0 ..< n {
                let a = UInt32(j * n + i), b = UInt32(j * n + (i + 1) % n), c = a + UInt32(n), d = b + UInt32(n)
                indices += [a, b, c, b, d, c]
            }
        }
        let wall = geometry(positions: positions, normals: shading, uvs: nil, indices: indices)
        wall.materials = [side]
        let node = SCNNode(geometry: wall)

        // 平的那两面：按原来的外形切成三角形，再把顶点挪到圆棱收进去的位置上（和圆棱的最后一圈对齐，不留缝）
        let triangles = triangulate(outline)
        func face(inset: CGFloat, z: CGFloat, facingFront: Bool, material: SCNMaterial) -> SCNNode {
            var points: [Float] = [], directions: [Float] = []
            for i in 0 ..< n {
                points += [Float(outline[i].x - normals[i].x * inset), Float(outline[i].y - normals[i].y * inset), Float(z)]
                directions += [0, 0, facingFront ? 1 : -1]
            }
            var order = triangles
            if !facingFront {
                for t in stride(from: 0, to: order.count, by: 3) { order.swapAt(t + 1, t + 2) }
            }
            let flat = geometry(positions: points, normals: directions, uvs: nil, indices: order)
            flat.materials = [material]
            return SCNNode(geometry: flat)
        }
        node.addChildNode(face(inset: frontRadius, z: front, facingFront: true, material: frontFace))
        if let backFace {
            node.addChildNode(face(inset: backRadius, z: back, facingFront: false, material: backFace))
        }
        return node
    }

    /// 把一个不自交的多边形（逆时针的一圈点）切成三角形，返回顶点的序号（切耳朵法）
    private static func triangulate(_ p: [CGPoint]) -> [UInt32] {
        func cross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGFloat {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        }
        var remaining = Array(0 ..< p.count)
        var result: [UInt32] = []
        var i = 0, misses = 0
        while remaining.count > 3, misses <= remaining.count {
            let m = remaining.count
            let ia = remaining[(i + m - 1) % m], ib = remaining[i % m], ic = remaining[(i + 1) % m]
            let a = p[ia], b = p[ib], c = p[ic]
            let turn = cross(a, b, c)
            if abs(turn) < 1e-10 {
                // 三点一线：中间那个点不构成三角形，直接拿掉
                remaining.remove(at: i % m)
                misses = 0
            } else if turn > 0, !remaining.contains(where: { k in
                k != ia && k != ib && k != ic && cross(a, b, p[k]) > 0 && cross(b, c, p[k]) > 0 && cross(c, a, p[k]) > 0
            }) {
                result += [UInt32(ia), UInt32(ib), UInt32(ic)]
                remaining.remove(at: i % m)
                misses = 0
            } else {
                i += 1
                misses += 1
            }
            if i >= remaining.count { i = 0 }
        }
        if remaining.count == 3 { result += remaining.map { UInt32($0) } }
        return result
    }

    private static func geometry(positions: [Float], normals: [Float], uvs: [Float]?, indices: [UInt32]) -> SCNGeometry {
        func source(_ values: [Float], _ semantic: SCNGeometrySource.Semantic, _ width: Int) -> SCNGeometrySource {
            SCNGeometrySource(data: values.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: semantic,
                              vectorCount: values.count / width, usesFloatComponents: true, componentsPerVector: width,
                              bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                              dataStride: MemoryLayout<Float>.size * width)
        }
        var sources = [source(positions, .vertex, 3), source(normals, .normal, 3)]
        if let uvs { sources.append(source(uvs, .texcoord, 2)) }
        let element = SCNGeometryElement(data: indices.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .triangles,
                                         primitiveCount: indices.count / 3, bytesPerIndex: MemoryLayout<UInt32>.size)
        return SCNGeometry(sources: sources, elements: [element])
    }

    /// 棱边磨成四分之一圆
    private static func roundEdge() -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 0, y: 1))
        path.curve(to: NSPoint(x: 1, y: 0), controlPoint1: NSPoint(x: 0.55, y: 1), controlPoint2: NSPoint(x: 1, y: 0.55))
        return path
    }

    // MARK: 模型

    /// 没连上时的「淡灰」：把表面的颜色换成一色的灰、磨得更哑。`ghost` 从 1 到 0 就是上色的过程
    private static let ghostShader = """
    #pragma arguments
    float ghost;
    float ghostLevel;
    #pragma body
    _surface.diffuse.rgb = mix(_surface.diffuse.rgb, float3(ghostLevel, ghostLevel, ghostLevel), ghost);
    _surface.roughness = mix(_surface.roughness, 0.78f, ghost);
    _surface.metalness = mix(_surface.metalness, 0.0f, ghost);
    """

    /// 会跟着「淡灰 / 真实颜色」变的材质，和各自在淡灰时的深浅（1 是标准的那个灰）
    private var tinted: [(material: SCNMaterial, shade: CGFloat)] {
        [(caseMaterial, 1), (dockMaterial, 0.84), (bodyMaterial, 1.07), (keyMaterial, 0.93),
         (strapMaterial, 0.76), (meshMaterial, 0.62), (grilleMaterial, 0.90), (logoMaterial, 1.22)]
    }

    private func buildModel() {
        for (material, _) in tinted {
            material.lightingModel = .physicallyBased
            material.metalness.contents = 0.0
            material.shaderModifiers = [.surface: Self.ghostShader]
        }
        assembly.position = SCNVector3(0, -Self.lift, 0)
        model.addChildNode(assembly)

        // 充电盒：软质磨砂的深灰色。下面是整块的盒身，上面盖一层盒面，盒面在右上角让出一块低台
        caseMaterial.roughness.contents = 0.56
        dockMaterial.roughness.contents = 0.64
        // 盒身的正面只在低台那里露出来，颜色深一些；侧面和背面和盒面一个颜色
        shell.append(Self.slab(Self.caseOutline(), back: -Self.caseDepth / 2, front: Self.dockTop,
                               backRadius: 0.13, frontRadius: 0.05,
                               side: caseMaterial, frontFace: dockMaterial, backFace: caseMaterial))
        shell.append(Self.slab(Self.lidOutline(), back: Self.dockTop, front: Self.caseDepth / 2,
                               backRadius: 0, frontRadius: 0.085,
                               side: caseMaterial, frontFace: caseMaterial, backFace: nil))

        // 盒面上的标志：圆环在盒面正中略偏下，一竖斜着往右上去，顶上一小横。比盒面浅一档、亮一点
        logoMaterial.roughness.contents = 0.42
        let logo = Self.logoNode(material: logoMaterial)
        logo.position = SCNVector3(-0.005, -0.103, Self.caseDepth / 2 + 0.004)
        shell.append(logo)
        shell.forEach { assembly.addChildNode($0) }

        // 录音豆：坐在低台上，比盒面高出一截
        bean.position = SCNVector3(Self.beanOffset.x, Self.beanOffset.y, Self.dockTop + Self.halfDepth - 0.07)
        assembly.addChildNode(bean)

        bodyMaterial.roughness.contents = 0.40
        let body = SCNNode(geometry: Self.bodyGeometry())
        body.geometry?.materials = [bodyMaterial]
        body.categoryBitMask = 1 | Self.sheenMask
        bean.addChildNode(body)

        // 上下两条收音孔：一圈金属边，里面是金属网
        meshMaterial.diffuse.contents = Self.meshTexture()
        meshMaterial.roughness.contents = 0.42
        meshMaterial.metalness.contents = 0.55
        grilleMaterial.diffuse.contents = NSColor(white: 0.52, alpha: 1)
        grilleMaterial.roughness.contents = 0.32
        grilleMaterial.metalness.contents = 0.8
        for side in [CGFloat(1), -1] {
            let r: CGFloat = 0.745
            let holder = SCNNode()
            holder.position = SCNVector3(0, side * r, Self.frontHeight(at: r))
            holder.eulerAngles = SCNVector3(-side * Self.frontSlope(at: r), 0, 0)
            let rimPath = NSBezierPath(roundedRect: NSRect(x: -0.215, y: -0.085, width: 0.43, height: 0.17), xRadius: 0.085, yRadius: 0.085)
            rimPath.flatness = 0.002
            let rimShape = SCNShape(path: rimPath, extrusionDepth: 0.02)
            rimShape.materials = [grilleMaterial]
            let rimNode = SCNNode(geometry: rimShape)
            rimNode.position = SCNVector3(0, 0, -0.004)
            holder.addChildNode(rimNode)
            let face = SCNPlane(width: 0.37, height: 0.11)
            face.cornerRadius = 0.055
            face.cornerSegmentCount = 12
            face.materials = [meshMaterial]
            let faceNode = SCNNode(geometry: face)
            faceNode.position = SCNVector3(0, 0, 0.0075)
            holder.addChildNode(faceNode)
            bean.addChildNode(holder)
        }

        // 指示灯：上面那条收音孔下方的一个小点，亮的时候周围带一圈光晕
        let ledR: CGFloat = 0.55
        let ledHolder = SCNNode()
        ledHolder.position = SCNVector3(0, ledR, Self.frontHeight(at: ledR))
        ledHolder.eulerAngles = SCNVector3(-Self.frontSlope(at: ledR), 0, 0)
        ledMaterial.lightingModel = .constant
        ledMaterial.diffuse.contents = NSColor(white: 0.06, alpha: 1)
        let dot = SCNCylinder(radius: 0.036, height: 0.012)
        dot.radialSegmentCount = 32
        dot.materials = [ledMaterial]
        let dotNode = SCNNode(geometry: dot)
        dotNode.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
        dotNode.position = SCNVector3(0, 0, -0.002)
        ledHolder.addChildNode(dotNode)
        glowMaterial.lightingModel = .constant
        glowMaterial.diffuse.contents = Self.glowTexture()
        glowMaterial.blendMode = .add
        glowMaterial.writesToDepthBuffer = false
        glowMaterial.isDoubleSided = false
        glowMaterial.transparency = 0
        let glow = SCNPlane(width: 0.62, height: 0.62)
        glow.materials = [glowMaterial]
        let glowNode = SCNNode(geometry: glow)
        glowNode.position = SCNVector3(0, 0, 0.012)
        glowNode.renderingOrder = 10
        ledHolder.addChildNode(glowNode)
        bean.addChildNode(ledHolder)

        // 侧键：贴着右侧边沿的一条，微微鼓出来
        keyMaterial.roughness.contents = 0.40
        let span: CGFloat = 0.27
        let keyPath = NSBezierPath()
        keyPath.appendArc(withCenter: .zero, radius: 1.035, startAngle: -span * 180 / .pi, endAngle: span * 180 / .pi)
        keyPath.appendArc(withCenter: .zero, radius: 0.90, startAngle: span * 180 / .pi, endAngle: -span * 180 / .pi, clockwise: true)
        keyPath.close()
        keyPath.flatness = 0.002
        let keyShape = SCNShape(path: keyPath, extrusionDepth: 0.30)
        keyShape.chamferRadius = 0.045
        keyShape.chamferMode = .both
        keyShape.materials = [keyMaterial]
        bean.addChildNode(SCNNode(geometry: keyShape))

        // 挂带：从录音豆背后伸出来的一段织带，越过盒子的上沿
        strapMaterial.diffuse.contents = Self.weaveTexture()
        strapMaterial.diffuse.wrapS = .repeat
        strapMaterial.diffuse.wrapT = .repeat
        strapMaterial.roughness.contents = 0.85
        let strapBase: CGFloat = 0.55
        let strapPath = NSBezierPath(roundedRect: NSRect(x: -0.34, y: 0, width: 0.68, height: Self.strapTop - strapBase), xRadius: 0.10, yRadius: 0.10)
        strapPath.flatness = 0.002
        let strap = SCNShape(path: strapPath, extrusionDepth: 0.17)
        strap.chamferRadius = 0.05
        strap.chamferMode = .both
        strap.chamferProfile = Self.roundEdge()
        strap.materials = [strapMaterial]
        let strapNode = SCNNode(geometry: strap)
        strapNode.position = SCNVector3(0, strapBase, -Self.halfDepth + 0.07 + 0.11)
        bean.addChildNode(strapNode)
    }

    /// 盒面上的那个标志（照着实物上的样子描的）：一个圆环，右边一竖斜着往上，顶上隔一道缝是一小横。
    /// 原点在圆环的圆心
    private static func logoNode(material: SCNMaterial) -> SCNNode {
        let node = SCNNode()
        func add(_ path: NSBezierPath) {
            path.flatness = 0.001
            let shape = SCNShape(path: path, extrusionDepth: 0.006)
            shape.materials = [material]
            node.addChildNode(SCNNode(geometry: shape))
        }
        /// 几个角都磨圆一点的多边形
        func polygon(_ points: [CGPoint], radius: CGFloat) -> NSBezierPath {
            let path = NSBezierPath()
            let n = points.count
            let start = CGPoint(x: (points[n - 1].x + points[0].x) / 2, y: (points[n - 1].y + points[0].y) / 2)
            path.move(to: start)
            for i in 0 ..< n {
                path.appendArc(from: points[i], to: points[(i + 1) % n], radius: radius)
            }
            path.close()
            return path
        }
        let ring = NSBezierPath(ovalIn: NSRect(x: -0.247, y: -0.247, width: 0.494, height: 0.494))
        ring.appendOval(in: NSRect(x: -0.120, y: -0.120, width: 0.230, height: 0.230))
        ring.windingRule = .evenOdd
        add(ring)
        add(polygon([CGPoint(x: 0.170, y: 0.283), CGPoint(x: 0.291, y: 0.310), CGPoint(x: 0.254, y: -0.036),
                     CGPoint(x: 0.133, y: -0.063)], radius: 0.012))
        add(polygon([CGPoint(x: 0.196, y: 0.371), CGPoint(x: 0.211, y: 0.480), CGPoint(x: 0.451, y: 0.509),
                     CGPoint(x: 0.436, y: 0.397)], radius: 0.014))
        return node
    }

    /// 机身：一条超椭圆绕中轴转一圈。比「圆柱倒个角」更像一颗磨圆的豆子
    private static func bodyGeometry() -> SCNGeometry {
        let rings = 96, segments = 144
        let n = Float(roundness), depth = Float(halfDepth)
        var positions: [Float] = [], normals: [Float] = [], uvs: [Float] = []
        positions.reserveCapacity((rings + 1) * (segments + 1) * 3)
        for i in 0 ... rings {
            let t = Float(i) / Float(rings) * .pi // 0 是正面中心，π 是背面中心
            let s = sin(t), c = cos(t)
            let front: Float = c >= 0 ? 1 : -1
            let r = pow(abs(s), 2 / n)
            let z = depth * front * pow(abs(c), 2 / n)
            // 法线取隐式曲面 r^n + (|z|/depth)^n = 1 的梯度方向
            var nr = pow(r, n - 1)
            var nz = front * pow(abs(z) / depth, n - 1) / depth
            let length = max(sqrt(nr * nr + nz * nz), 1e-6)
            nr /= length
            nz /= length
            for j in 0 ... segments {
                let a = Float(j) / Float(segments) * 2 * .pi
                positions += [r * cos(a), r * sin(a), z]
                normals += [nr * cos(a), nr * sin(a), nz]
                uvs += [Float(j) / Float(segments), Float(i) / Float(rings)]
            }
        }
        var indices: [UInt32] = []
        indices.reserveCapacity(rings * segments * 6)
        for i in 0 ..< rings {
            for j in 0 ..< segments {
                let a = UInt32(i * (segments + 1) + j), b = a + UInt32(segments + 1)
                indices += [a, b, a + 1, a + 1, b, b + 1]
            }
        }
        return geometry(positions: positions, normals: normals, uvs: uvs, indices: indices)
    }

    // MARK: 贴图（都是现画的）

    private static func image(_ width: Int, _ height: Int, _ draw: (CGContext) -> Void) -> NSImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(context)
        return NSImage(cgImage: context.makeImage()!, size: NSSize(width: width, height: height))
    }

    /// 收音孔里的金属网：深底上一排排小圆点
    private static func meshTexture() -> NSImage {
        image(468, 120) { g in
            g.setFillColor(CGColor(gray: 0.03, alpha: 1))
            g.fill(CGRect(x: 0, y: 0, width: 468, height: 120))
            let step: CGFloat = 19.5, radius: CGFloat = 5.6
            var row = 0
            var y: CGFloat = step * 0.62
            while y < 120 {
                var x: CGFloat = row % 2 == 0 ? step * 0.5 : step
                while x < 468 {
                    g.setFillColor(CGColor(gray: 0.46, alpha: 1))
                    g.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
                    g.setFillColor(CGColor(gray: 0.72, alpha: 1))
                    g.fillEllipse(in: CGRect(x: x - radius * 0.45, y: y, width: radius * 0.9, height: radius * 0.9))
                    x += step
                }
                y += step * 0.86
                row += 1
            }
        }
    }

    /// 指示灯的光晕：中间亮、往外淡出的一团
    private static func glowTexture() -> NSImage {
        image(256, 256) { g in
            let colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0.34), CGColor(gray: 1, alpha: 0.08), CGColor(gray: 1, alpha: 0)] as CFArray
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors, locations: [0, 0.16, 0.45, 1])!
            g.drawRadialGradient(gradient, startCenter: CGPoint(x: 128, y: 128), startRadius: 0,
                                 endCenter: CGPoint(x: 128, y: 128), endRadius: 128, options: [])
        }
    }

    /// 挂带的织纹：很浅的斜纹
    private static func weaveTexture() -> NSImage {
        image(64, 64) { g in
            // 织带和机身一样带一点冷色
            g.setFillColor(CGColor(srgbRed: 0.072, green: 0.081, blue: 0.085, alpha: 1))
            g.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            g.setStrokeColor(CGColor(srgbRed: 0.102, green: 0.115, blue: 0.120, alpha: 1))
            g.setLineWidth(1.4)
            for k in stride(from: -64, through: 64, by: 4) {
                g.move(to: CGPoint(x: CGFloat(k), y: 0))
                g.addLine(to: CGPoint(x: CGFloat(k + 64), y: 64))
            }
            g.strokePath()
        }
    }

    /// 环境光：一间摄影棚。顶上一块大柔光箱，左右各一条灯带，地面是暗的。深色的机身靠它反出轮廓
    private static func studioEnvironment() -> NSImage {
        image(1024, 512) { g in
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            // CGContext 的原点在左下：y 大的是天
            let sky = CGGradient(colorsSpace: space, colors: [CGColor(gray: 0.02, alpha: 1), CGColor(gray: 0.10, alpha: 1),
                                                             CGColor(gray: 0.30, alpha: 1)] as CFArray, locations: [0, 0.45, 1])!
            g.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: 512), options: [])
            func softbox(_ center: CGPoint, _ size: CGSize, _ brightness: CGFloat) {
                g.saveGState()
                g.translateBy(x: center.x, y: center.y)
                g.scaleBy(x: size.width / 2, y: size.height / 2)
                let light = CGGradient(colorsSpace: space, colors: [CGColor(gray: 1, alpha: brightness), CGColor(gray: 1, alpha: brightness * 0.85),
                                                                   CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0, 0.55, 1])!
                g.drawRadialGradient(light, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
                g.restoreGState()
            }
            softbox(CGPoint(x: 512, y: 470), CGSize(width: 900, height: 190), 1)   // 顶
            softbox(CGPoint(x: 250, y: 300), CGSize(width: 90, height: 330), 0.95) // 左灯带
            softbox(CGPoint(x: 780, y: 300), CGSize(width: 120, height: 360), 1)   // 右灯带
            softbox(CGPoint(x: 512, y: 250), CGSize(width: 260, height: 200), 0.35) // 正面补光
            softbox(CGPoint(x: 30, y: 280), CGSize(width: 160, height: 300), 0.6)  // 背后
            softbox(CGPoint(x: 1000, y: 280), CGSize(width: 160, height: 300), 0.6)
        }
    }

    // MARK: 状态

    /// 菜单是深色还是浅色。真实的颜色两种菜单上是同一个（实物那种略偏蓝的深灰，不因为菜单深就提亮）；
    /// 只有没连上时的淡灰跟着菜单的深浅走
    func setDark(_ dark: Bool) {
        self.dark = dark
        // 实物是一种偏冷的深灰：两种菜单上都用它本来的颜色，不因为菜单是深色就提亮
        func gray(_ v: CGFloat) -> NSColor {
            NSColor(srgbRed: v, green: v * 1.13, blue: v * 1.24, alpha: 1)
        }
        caseMaterial.diffuse.contents = NSColor(srgbRed: 0.090, green: 0.125, blue: 0.147, alpha: 1)
        dockMaterial.diffuse.contents = NSColor(srgbRed: 0.062, green: 0.086, blue: 0.102, alpha: 1)
        bodyMaterial.diffuse.contents = NSColor(srgbRed: 0.105, green: 0.125, blue: 0.150, alpha: 1)
        keyMaterial.diffuse.contents = NSColor(srgbRed: 0.110, green: 0.130, blue: 0.152, alpha: 1)
        logoMaterial.diffuse.contents = gray(0.36)
        // 淡灰的深浅（线性空间）：深色菜单上是一块中灰，浅色菜单上是一块浅灰
        let level: CGFloat = dark ? 0.17 : 0.50
        for (material, shade) in tinted {
            material.setValue(level * shade, forKey: "ghostLevel")
            material.setValue(ghost, forKey: "ghost")
        }
        if !isLit { setLED(.black, level: 0) }
    }

    /// 这种状态下整个模型该有多实。交给外面的视图整体去淡：
    /// 在模型上直接调透明度的话，各个零件各淡各的，会隔着机身看到背后的挂带
    static func opacity(for look: Look) -> CGFloat {
        switch look {
        case .off: return 0.5
        case .far: return 0.62
        case .searching, .missing, .connecting, .away, .ready, .capturing, .recording: return 1
        }
    }

    private var isLit: Bool {
        switch look {
        case .ready, .capturing, .recording, .connecting: return true
        case .off, .searching, .missing, .away, .far: return false
        }
    }

    /// 淡灰和真实颜色之间的过渡
    private func setGhost(_ target: CGFloat, animated: Bool) {
        model.removeAction(forKey: "ghost")
        let materials = tinted.map(\.material)
        let from = ghost
        ghost = target
        let sheen = self.sheen
        guard animated, from != target else {
            materials.forEach { $0.setValue(target, forKey: "ghost") }
            sheen.intensity = Self.sheenIntensity * (1 - target)
            return
        }
        // 上色慢一点，和「转一整圈落定」叠在一起；褪色快一点
        let duration: TimeInterval = target < from ? 1.0 : 0.5
        let action = SCNAction.customAction(duration: duration) { _, elapsed in
            let t = min(1, max(0, Double(elapsed) / duration))
            let eased = t * t * (3 - 2 * t)
            let value = from + (target - from) * CGFloat(eased)
            materials.forEach { $0.setValue(value, forKey: "ghost") }
            sheen.intensity = Self.sheenIntensity * (1 - value)
        }
        model.runAction(action, forKey: "ghost")
    }

    func apply(_ look: Look, animated: Bool) {
        let previous = self.look
        self.look = look
        setDark(dark)
        setGhost(look.isLive ? 0 : 1, animated: animated)

        // 指示灯
        model.removeAction(forKey: "led")
        switch look {
        case .ready: setLED(NSColor(calibratedRed: 1, green: 0.58, blue: 0.16, alpha: 1), level: 0.75)
        case .capturing: breathe(NSColor(calibratedRed: 1, green: 0.55, blue: 0.12, alpha: 1), period: 1.7)
        case .recording: breathe(NSColor(calibratedRed: 1, green: 0.20, blue: 0.16, alpha: 1), period: 2.4)
        case .connecting: breathe(NSColor(calibratedRed: 1, green: 0.58, blue: 0.16, alpha: 1), period: 0.9)
        case .off, .searching, .missing, .away, .far: setLED(.black, level: 0)
        }

        // 动作
        drift.removeAllActions()
        let home = SCNAction.rotateTo(x: 0, y: 0, z: 0, duration: animated ? 0.5 : 0, usesShortestUnitArc: true)
        home.timingMode = .easeInEaseOut
        switch look {
        case .off:
            drift.runAction(home)
        case .searching:
            let turn = SCNAction.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 6.5)
            drift.runAction(.repeatForever(turn))
        case .connecting:
            let turn = SCNAction.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 2.2)
            drift.runAction(.repeatForever(turn))
        case .missing, .away, .far:
            drift.runAction(.sequence([home, sway(yaw: 0.11, pitch: 0.025, period: 7)]))
        case .ready, .capturing, .recording:
            if animated, !previous.isLive {
                // 刚连上：转一整圈落定，颜色跟着上来，像它「到了」
                let spin = SCNAction.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 1.05)
                spin.timingMode = .easeOut
                drift.runAction(.sequence([home, spin, sway(yaw: 0.14, pitch: 0.03, period: 6.4)]))
                pop()
            } else {
                drift.runAction(.sequence([home, sway(yaw: 0.14, pitch: 0.03, period: 6.4)]))
            }
        }
    }

    /// 菜单刚打开：从侧面转过来、轻轻弹一下落定
    func enter() {
        pose.removeAllActions()
        pose.eulerAngles = SCNVector3(Self.restPitch + 0.08, Self.restYaw - 0.70, 0)
        let settle = SCNAction.rotateTo(x: Self.restPitch, y: Self.restYaw, z: 0, duration: 0.62, usesShortestUnitArc: true)
        settle.timingMode = .easeOut
        pose.runAction(settle)
        pop(from: 0.90)
    }

    private func pop(from start: CGFloat? = nil) {
        model.removeAction(forKey: "pop")
        if let start { model.scale = SCNVector3(start, start, start) }
        let up = SCNAction.scale(to: 1.05, duration: 0.24)
        up.timingMode = .easeOut
        let down = SCNAction.scale(to: 1, duration: 0.30)
        down.timingMode = .easeInEaseOut
        model.runAction(.sequence([up, down]), forKey: "pop")
    }

    private func sway(yaw: CGFloat, pitch: CGFloat, period: TimeInterval) -> SCNAction {
        func leg(_ x: CGFloat, _ y: CGFloat, _ time: TimeInterval) -> SCNAction {
            let action = SCNAction.rotateTo(x: x, y: y, z: 0, duration: time, usesShortestUnitArc: true)
            action.timingMode = .easeInEaseOut
            return action
        }
        return .sequence([leg(pitch, yaw, period / 4),
                          .repeatForever(.sequence([leg(-pitch, -yaw, period / 2), leg(pitch, yaw, period / 2)]))])
    }

    private func setLED(_ color: NSColor, level: CGFloat) {
        let lit = level > 0
        // 灭着的时候：真实颜色下是一个深色的小点；淡灰的时候跟着淡下去，不然像一粒脏东西
        let unlit = look.isLive ? NSColor(white: 0.06, alpha: 1) : NSColor(white: dark ? 0.30 : 0.62, alpha: 1)
        ledMaterial.diffuse.contents = lit ? color.blended(withFraction: 0.35 * level, of: .white) ?? color : unlit
        glowMaterial.multiply.contents = color
        glowMaterial.transparency = level * 0.7
    }

    private func breathe(_ color: NSColor, period: TimeInterval) {
        setLED(color, level: 1)
        let glow = glowMaterial
        let action = SCNAction.customAction(duration: period) { _, elapsed in
            let phase = Double(elapsed) / period
            glow.transparency = 0.30 + 0.60 * CGFloat(0.5 - 0.5 * cos(phase * 2 * .pi))
        }
        model.runAction(.repeatForever(action), forKey: "led")
    }

    /// 给应用图标摆的样子：只有一颗录音豆（充电盒藏起来），真实的颜色，指示灯亮着，放在画面正中。
    /// 挂带朝左平伸，和菜单栏图标、和别在衣襟上的样子一个朝向。`scale` 是放大多少
    func stageForAppIcon(scale: CGFloat) {
        apply(.ready, animated: false)
        drift.removeAllActions()
        drift.eulerAngles = SCNVector3Zero
        model.removeAllActions()
        model.scale = SCNVector3(scale, scale, scale)
        shell.forEach { $0.isHidden = true }
        assembly.position = SCNVector3Zero
        // 机身加挂带是一个偏左的长条：往右挪一点，整体在画面里才居中
        bean.position = SCNVector3((Self.strapTop - 1) / 2 - 0.06, 0, 0)
        bean.eulerAngles = SCNVector3(0, 0, CGFloat.pi / 2)
        pose.eulerAngles = SCNVector3(0.13, -0.17, 0)
        cameraNode.position.y = 0
    }

    /// 开发用：转到某个角度，出图核对侧面和背面
    func debugTurn(_ yaw: CGFloat) {
        drift.removeAllActions()
        drift.eulerAngles = SCNVector3(0, yaw, 0)
    }

    /// 鼠标在上面移动：朝鼠标那边偏一点（x、y 取 −1…1；nil 是鼠标移开了）
    func tilt(_ point: CGPoint?) {
        SCNTransaction.begin()
        SCNTransaction.animationDuration = point == nil ? 0.6 : 0.22
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeOut)
        rig.eulerAngles = point.map { SCNVector3(-$0.y * 0.12, $0.x * 0.24, 0) } ?? SCNVector3Zero
        SCNTransaction.commit()
    }
}
