import SwiftUI

/// The push-to-talk control: a glass Aero orb inside a spinning Tron identity-disc ring.
/// Purely visual; the caller attaches the press gesture.
struct TalkOrb: View {
    enum Mode: Equatable {
        case idle, transmitting, receiving, disabled
    }

    var mode: Mode
    /// Outer diameter, rings included.
    var diameter: CGFloat = 300
    var pressed = false
    /// Everyone on the channel has a post-quantum link (protocol 2): the mic becomes a quantum lock.
    var quantumSafe = false
    /// "HOLD TO TALK" under the icon; off where the orb is too small to read it.
    var showsCaption = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spin = SpinClock()

    private var orbSize: CGFloat { diameter * 0.667 }
    private var hot: Bool { mode == .transmitting }
    private var ringsTurning: Bool { pressed || mode == .transmitting || mode == .receiving }

    private var spinPeriod: Double {
        switch mode {
        case .idle, .disabled: return 26
        case .receiving: return 9
        case .transmitting: return 5
        }
    }

    var body: some View {
        ZStack {
            rings
            // Halo: a blurred disc behind the orb.
            Circle()
                .fill(RadialGradient(colors: [NX.cyan.opacity(glowStrength), Color(hex: 0x00A0FF, opacity: glowStrength * 0.35), .clear],
                                     center: .center, startRadius: orbSize * 0.3, endRadius: diameter * 0.5))
                .frame(width: diameter, height: diameter)
                .blur(radius: diameter * 0.04)
            orb
        }
        .frame(width: diameter, height: diameter)
        .opacity(mode == .disabled ? 0.45 : 1)
        .animation(.easeOut(duration: 0.25), value: mode)
        .animation(.spring(response: 0.2, dampingFraction: 0.6), value: pressed)
    }

    private var glowStrength: Double {
        switch mode {
        case .idle, .disabled: return 0.45
        case .receiving: return 0.7
        case .transmitting: return 0.9
        }
    }

    private var rings: some View {
        // The rings turn only while something is happening (pressed, talking, listening): a
        // 30 fps redraw on an idle screen is a steady drain for nothing.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || !ringsTurning)) { timeline in
            // Turns so far, advanced at the current speed, so changing speed (idle → talking)
            // never makes the rings jump, and the slower inner ring never snaps back at a lap.
            let turns = reduceMotion ? 0 : spin.advance(to: timeline.date, period: spinPeriod)
            let outer = turns.truncatingRemainder(dividingBy: 1) * 360
            let inner = -(turns * 0.65).truncatingRemainder(dividingBy: 1) * 360
            ZStack {
                // Identity-disc segments.
                Circle()
                    .inset(by: 3)
                    .stroke(hot ? NX.whiteHot : NX.cyan,
                            style: StrokeStyle(lineWidth: hot ? 3 : 2,
                                               dash: fitted([120, 18, 24, 18, 60, 18], radius: diameter / 2 - 3)))
                    .rotationEffect(.degrees(outer))
                // Inner tick ring, counter-rotating.
                Circle()
                    .inset(by: diameter * 0.073)
                    .stroke(NX.frost.opacity(hot ? 0.9 : 0.55),
                            style: StrokeStyle(lineWidth: 1, dash: fitted([3, 9], radius: diameter * (0.5 - 0.073))))
                    .rotationEffect(.degrees(inner))
                // Four index marks.
                ForEach(0..<4) { i in
                    Capsule()
                        .fill(hot ? NX.whiteHot : NX.cyan)
                        .frame(width: 2, height: diameter * 0.06)
                        .offset(y: -diameter * 0.44)
                        .rotationEffect(.degrees(Double(i) * 90 + inner))
                }
            }
            .neonGlow(NX.cyan, radius: hot ? 10 : 6)
        }
    }

    /// Scales dash lengths drawn for a 300 pt ring to this ring's size, then stretches them so
    /// the pattern repeats a whole number of times around the circle (no odd piece where it meets).
    private func fitted(_ values: [CGFloat], radius: CGFloat) -> [CGFloat] {
        let circumference = 2 * .pi * max(1, radius)
        let pattern = values.reduce(0, +) * diameter / 300
        let repeats = max(1, (circumference / pattern).rounded())
        let scale = circumference / (repeats * values.reduce(0, +))
        return values.map { $0 * scale }
    }

    private var orb: some View {
        ZStack {
            Circle().fill(RadialGradient(colors: bodyColors, center: UnitPoint(x: 0.5, y: hot ? 0.38 : 0.3),
                                         startRadius: 0, endRadius: orbSize * 0.62))
            // Inner shading: darker toward the bottom, like a gel button.
            Circle().fill(LinearGradient(colors: [.clear, Color(hex: 0x001430, opacity: 0.45)],
                                         startPoint: .center, endPoint: .bottom))
            // The glossy top highlight.
            Ellipse()
                .fill(LinearGradient(colors: [.white.opacity(0.92), .white.opacity(0.15)], startPoint: .top, endPoint: .bottom))
                .frame(width: orbSize * 0.7, height: orbSize * 0.39)
                .offset(y: -orbSize * 0.255)
            label.offset(y: orbSize * 0.07)
            Circle().strokeBorder(hot ? .white : Color(hex: 0xC8FAFF, opacity: 0.85), lineWidth: 2)
        }
        .frame(width: orbSize, height: orbSize)
        .scaleEffect(pressed || hot ? 0.96 : 1)
        .shadow(color: .black.opacity(0.5), radius: 14, y: 10)
    }

    private var bodyColors: [Color] {
        hot
            ? [.white, Color(hex: 0xE6FFFF), Color(hex: 0x7FF7FF), Color(hex: 0x00D4F5), Color(hex: 0x0077A8), Color(hex: 0x012A44)]
            : [Color(hex: 0xDFFEFF), Color(hex: 0x6EE8FF), Color(hex: 0x10B3E6), Color(hex: 0x075C8A), Color(hex: 0x02223A)]
    }

    private var label: some View {
        VStack(spacing: orbSize * 0.04) {
            if quantumSafe && mode != .receiving {
                QuantumLock(size: orbSize * iconScale, charging: mode == .transmitting, color: textColor)
            } else {
                Image(systemName: iconName)
                    .font(.system(size: orbSize * iconScale, weight: .medium))
            }
            if showsCaption { captionText }
        }
        .foregroundStyle(textColor)
    }

    /// Without the caption the icon fills more of the orb.
    private var iconScale: CGFloat { showsCaption ? 0.2 : 0.34 }

    private var captionText: some View {
            Text(caption)
                .font(NX.label(max(12, orbSize * 0.078), .bold))
                .tracking(orbSize * 0.012)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                // A faint light edge keeps the dark text crisp on the bright gel.
                .shadow(color: .white.opacity(0.75), radius: 0.6)
                .shadow(color: .white.opacity(0.35), radius: 3)
    }

    private var textColor: Color { hot ? Color(hex: 0x00182B) : Color(hex: 0x011526) }

    private var iconName: String {
        switch mode {
        case .idle, .disabled: return "mic"
        case .transmitting: return "mic.fill"
        case .receiving: return "speaker.wave.2.fill"
        }
    }

    private var caption: String {
        switch mode {
        case .idle: return "HOLD TO TALK"
        case .disabled: return "NO CHANNEL"
        case .transmitting: return "RELEASE"
        case .receiving: return "RECEIVING"
        }
    }
}

/// Decorative activity bars shown while audio flows (not a measured level).
struct ActivityBars: View {
    var count = 24
    var maxHeight: CGFloat = 30
    var active = true
    /// Follow the real audio (AudioLevelMeter) instead of the animated wave.
    var live = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: !active || reduceMotion)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let levels = live ? AudioLevelMeter.shared.recent(count) : []
            HStack(alignment: .center, spacing: 3) {
                ForEach(0..<count, id: \.self) { i in
                    let wave = sin(t * 7 + Double(i) * 0.9) * 0.5 + sin(t * 3.1 + Double(i) * 0.37) * 0.5
                    let amount = live ? Double(i < levels.count ? levels[i] : 0) : 0.25 + 0.75 * abs(wave)
                    let h = active ? max(4, maxHeight * CGFloat(amount)) : 4
                    Capsule()
                        .fill(LinearGradient(colors: [.white, NX.cyan], startPoint: .top, endPoint: .bottom))
                        .frame(width: 4, height: h)
                }
            }
            .frame(height: maxHeight)
            .neonGlow(NX.cyan, radius: 4)
        }
        .accessibilityHidden(true)
    }
}

/// Accumulates rotation at a speed that can change, so the rings keep turning smoothly.
final class SpinClock {
    private var turns: Double = 0
    private var last: Date?

    func advance(to now: Date, period: Double) -> Double {
        if let last {
            let dt = min(max(0, now.timeIntervalSince(last)), 0.25)   // resume without a leap
            turns += dt / period
            // Keep it small; 20 turns is also a whole number (13) of inner-ring turns.
            if turns >= 20 { turns -= 20 }
        }
        last = now
        return turns
    }
}

/// A padlock with two electron orbits around it: the link is post-quantum. While talking, the
/// electrons spin up ("charging") and their orbits glow; afterwards they coast back down.
struct QuantumLock: View {
    var size: CGFloat
    /// Transmitting: accelerate.
    var charging = false
    var color: Color = NX.ink

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clock = OrbitClock()

    var body: some View {
        // The electrons keep orbiting slowly at rest (a still lock looks broken); 30 fps is
        // plenty for that, 60 while they're charging.
        TimelineView(.animation(minimumInterval: charging ? 1 / 60 : 1 / 30, paused: reduceMotion)) { timeline in
            let state = reduceMotion ? (phase: 0.0, energy: charging ? 1.0 : 0.0, precession: 0.0)
                                     : clock.advance(to: timeline.date, charging: charging)
            ZStack {
                Image(systemName: charging ? "lock.fill" : "lock")
                    .font(.system(size: size * 0.62, weight: .bold))
                    .foregroundStyle(color)
                // Square, with room for the glow: an orbit can turn to any angle, vertical included.
                // (Larger than the layout frame below; frames don't clip, so it just overhangs.)
                Canvas { context, canvas in
                    draw(in: &context, size: canvas, phase: state.phase, energy: state.energy, precession: state.precession)
                }
                .frame(width: size * 1.9, height: size * 1.9)
                .allowsHitTesting(false)
            }
        }
        .frame(width: size * 1.45, height: size * 1.15)
        .accessibilityLabel("Post-quantum link")
    }

    private func draw(in context: inout GraphicsContext, size canvas: CGSize, phase: Double, energy: Double, precession: Double) {
        let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
        let a = size * 0.68, b = size * 0.25
        let line = max(1, size * 0.055)
        // The orbit planes precess while charging, and park as an X (±45°) at rest.
        if energy > 0.05 { context.addFilter(.shadow(color: NX.cyan.opacity(0.9 * energy), radius: size * 0.12 * energy)) }
        for (i, tilt) in [-45.0, 45.0].enumerated() {
            let angle = Angle.degrees(tilt + (i == 0 ? precession : -precession))
            let transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle.radians)
            let orbit = Path(ellipseIn: CGRect(x: -a, y: -b, width: 2 * a, height: 2 * b)).applying(transform)
            context.stroke(orbit, with: .color(color.opacity(0.55 + 0.45 * energy)), lineWidth: line * (1 + 0.4 * energy))
            // The electron, with a trail that lengthens as it speeds up.
            // Both electrons go round clockwise, a quarter turn apart: when one is at the top or
            // bottom of its orbit the other is halfway along, so they never peak together.
            let start = (phase + Double(i) * 0.25) * 2 * .pi
            let trail = 1 + Int(6 * energy)
            for k in 0..<trail {
                let t = start - Double(k) * 0.16
                let point = CGPoint(x: a * cos(CGFloat(t)), y: b * sin(CGFloat(t))).applying(transform)
                let r = size * 0.085 * (1 - Double(k) / Double(trail + 1))
                let dot = Path(ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
                context.fill(dot, with: .color((k == 0 ? color : NX.cyan).opacity(1 - Double(k) / Double(trail + 1))))
            }
        }
    }
}

/// Electron phase with momentum: spins up quickly while charging, coasts down gently after.
final class OrbitClock {
    static let idleSpeed = 0.18   // turns per second
    static let chargedSpeed = 10.4   // four times the old peak; rest is unchanged
    private var phase: Double = 0
    private var speed = OrbitClock.idleSpeed
    private var last: Date?

    /// How far the orbit planes have turned, in degrees. They turn only with the energy above
    /// rest, and settle on the nearest multiple of 90° as the electrons slow, so the two orbits
    /// come to rest as an X.
    private var precession: Double = 0

    func advance(to now: Date, charging: Bool) -> (phase: Double, energy: Double, precession: Double) {
        if let last {
            let dt = min(max(0, now.timeIntervalSince(last)), 0.25)
            let target = charging ? Self.chargedSpeed : Self.idleSpeed
            // A long, gradual spin-up (top speed after about eight seconds) and an equally
            // gradual coast back down once the transmission ends.
            let tau = charging ? 2.8 : 2.8
            speed += (target - speed) * (1 - exp(-dt / tau))
            phase += speed * dt
            if phase >= 1000 { phase -= 1000 }
            let energy = min(1, max(0, (speed - Self.idleSpeed) / (Self.chargedSpeed - Self.idleSpeed)))
            // Turn with the charge; as it fades, ease onto the nearest X.
            precession += energy * 40 * dt
            if energy < 0.35 {
                let park = (precession / 90).rounded() * 90
                precession += (park - precession) * (1 - exp(-dt / 0.8)) * (1 - energy / 0.35)
            }
            if precession >= 3600 { precession -= 3600 }
        }
        last = now
        let energy = (speed - Self.idleSpeed) / (Self.chargedSpeed - Self.idleSpeed)
        return (phase, min(1, max(0, energy)), precession)
    }
}
