use crate::injector::Rect;
use keyarc_core::{
    config::{EdgeSettings, Side},
    input::{ScanCode, windows_to_hid},
    wire::ScreenInfo,
};

use std::sync::atomic::{AtomicU64, Ordering};

const REVOKED: u64 = u64::MAX;

/// An emergency raised by a hook must win over a concurrent activation.
pub struct CaptureRoute(AtomicU64);

impl Default for CaptureRoute {
    fn default() -> Self {
        Self(AtomicU64::new(REVOKED))
    }
}

impl CaptureRoute {
    pub fn generation(&self) -> u64 {
        let value = self.0.load(Ordering::Acquire);
        if value == REVOKED { 0 } else { value }
    }

    pub fn prepare(&self) {
        self.0.store(0, Ordering::Release);
    }

    pub fn revoke(&self) {
        self.0.store(REVOKED, Ordering::Release);
    }

    pub fn activate(&self, generation: u64) -> bool {
        generation != 0
            && generation != REVOKED
            && match self
                .0
                .compare_exchange(0, generation, Ordering::AcqRel, Ordering::Acquire)
            {
                Ok(_) => true,
                Err(current) => current == generation,
            }
    }
}

/// The session thread is the sole writer. A disabled shortcut neither swallows
/// the local key nor revives a queued request after a later re-enable.
#[derive(Default)]
pub struct SwitchGate(AtomicU64);

impl SwitchGate {
    pub fn set(&self, allowed: bool) -> bool {
        let value = self.0.load(Ordering::Relaxed);
        if (value & 1 != 0) == allowed {
            return false;
        }
        self.0.store(value.wrapping_add(1), Ordering::Release);
        true
    }

    pub fn token(&self) -> Option<u64> {
        let value = self.0.load(Ordering::Acquire);
        (value & 1 != 0).then_some(value)
    }
}

#[test]
fn disabled_switch_does_not_swallow_or_replay_old_shortcuts() {
    let gate = SwitchGate::default();
    assert_eq!(gate.token(), None);
    assert!(gate.set(true));
    let previous = gate.token().unwrap();
    assert!(!gate.set(true));
    assert!(gate.set(false));
    assert_eq!(gate.token(), None);
    assert!(gate.set(true));
    assert_ne!(gate.token().unwrap(), previous);
}

pub const KVM_INJECTED: usize = 0x4b41_4b56;
pub const EXTRA_INFO: usize = KVM_INJECTED;
pub const LOCAL_SYNTHETIC: usize = 0x4b41_4c53;

pub fn synthetic(extra: usize) -> bool {
    matches!(extra, KVM_INJECTED | LOCAL_SYNTHETIC)
}

pub fn accepts_event(flags: u32, injected_mask: u32, extra: usize) -> bool {
    flags & injected_mask == 0 && !synthetic(extra)
}

pub fn physical_raw(device: usize, extra: u32) -> bool {
    device != 0 && !synthetic(extra as usize)
}

/// Defer only until matching Raw Input or the next ordered event. Neither
/// the delta nor a missing device handle is evidence of a physical wheel.
pub struct PendingWheel {
    pub generation: u64,
    pub time: u32,
    pub delta: i16,
    pub horizontal: bool,
    pub extra: usize,
}

impl PendingWheel {
    pub fn matches(
        &self,
        time: u32,
        delta: i16,
        horizontal: bool,
        device: usize,
        extra: u32,
    ) -> bool {
        physical_raw(device, extra)
            && extra & 0xffffff00 != 0xff515700
            && self.extra & 0xffffff00 != 0xff515700
            && self.delta == delta
            && self.horizontal == horizontal
            && time.wrapping_sub(self.time) <= 25
    }
    pub fn input(&self, confirmed: bool) -> keyarc_core::wire::Input {
        use keyarc_core::wire::Input;
        let n = i32::from(self.delta);
        let (x, y) = if self.horizontal { (n, 0) } else { (0, n) };
        if confirmed {
            Input::MouseWheel { x, y }
        } else {
            Input::Wheel { x, y }
        }
    }
}

#[derive(Default)]
pub struct LocalMotion {
    generation: u64,
    samples: std::collections::VecDeque<(u64, f64)>,
    total: f64,
    absolute: Option<(usize, i32, i32)>,
}

impl LocalMotion {
    pub fn moved(
        &mut self,
        generation: u64,
        ms: u64,
        dpi: u32,
        absolute_device: Option<usize>,
        point: (i32, i32),
    ) -> bool {
        if self.generation != generation {
            self.samples.clear();
            self.total = 0.0;
            self.absolute = None;
            self.generation = generation;
        }
        if generation == 0 {
            return false;
        }
        let (x, y) = point;
        let (dx, dy) = if let Some(device) = absolute_device {
            let Some((_, old_x, old_y)) = self
                .absolute
                .replace((device, x, y))
                .filter(|(d, _, _)| *d == device)
            else {
                return false;
            };
            (x.saturating_sub(old_x), y.saturating_sub(old_y))
        } else {
            point
        };
        let distance = f64::from(dx).hypot(f64::from(dy)) * 96.0 / f64::from(dpi.max(1));
        if distance == 0.0 {
            return false;
        }
        while self
            .samples
            .front()
            .is_some_and(|(time, _)| ms.wrapping_sub(*time) > 400)
        {
            if let Some((_, value)) = self.samples.pop_front() {
                self.total -= value;
            }
        }
        if self.samples.is_empty() {
            self.total = 0.0;
        }
        self.total += distance;
        if let Some((_, value)) = self.samples.back_mut().filter(|(time, _)| *time == ms) {
            *value += distance;
        } else {
            self.samples.push_back((ms, distance));
        }
        self.total >= 24.0 - 1e-9
    }
}

pub fn physical_key(scan: u32, extended: bool) -> Option<u16> {
    windows_to_hid(ScanCode {
        make: u8::try_from(scan).ok()?,
        is_extended: extended,
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Monitor {
    pub rect: Rect,
    pub dpi: u32,
}

impl Monitor {
    pub fn metadata(self, generation: u32, count: u16) -> ScreenInfo {
        let dpi = u64::from(self.dpi.max(1));
        let dips = |px: i32| (u64::from(px.max(1) as u32) * 96 + dpi / 2) / dpi;
        ScreenInfo {
            screen_gen: generation,
            logical_width: dips(self.rect.width) as u32,
            logical_height: dips(self.rect.height) as u32,
            scale_percent: ((dpi * 100 + 48) / 96).min(u64::from(u16::MAX)) as u16,
            physical_width: self.rect.width.max(0) as u32,
            physical_height: self.rect.height.max(0) as u32,
            display_count: count,
            display_name: None,
        }
    }

    pub fn pixels(self, dips: u16) -> i32 {
        ((u64::from(dips) * u64::from(self.dpi) + 48) / 96).min(i32::MAX as u64) as i32
    }
}

pub fn return_point(
    monitors: &[Monitor],
    entry: (i32, i32),
    seam: Option<Seam>,
    position: Option<u16>,
) -> Option<(i32, i32)> {
    if let Some((seam, pos)) = seam
        .zip(position)
        .filter(|(s, _)| monitors.contains(&s.monitor))
    {
        return Some(seam.restore(pos));
    }
    let contains = |r: Rect, (x, y): (i32, i32)| {
        x >= r.x && x < r.x + r.width && y >= r.y && y < r.y + r.height
    };
    let r = monitors
        .iter()
        .find(|m| contains(m.rect, entry))
        .or_else(|| monitors.iter().find(|m| contains(m.rect, (0, 0))))?
        .rect;
    Some((r.x + r.width / 2, r.y + r.height / 2))
}

#[derive(Default)]
pub struct Pressure {
    sample: Option<(Seam, u128, std::time::Instant, std::time::Instant, i32)>,
}

impl Pressure {
    pub fn peer(&self) -> Option<u128> {
        self.sample.map(|(_, peer, ..)| peer)
    }

    pub fn progress(&self, now: std::time::Instant, settings: &EdgeSettings) -> Option<f32> {
        let (s, _, first, _, total) = self.sample?;
        Some(
            ((now.duration_since(first).as_secs_f32() * 1000. / settings.dwell_ms.max(1) as f32)
                .min(total as f32 / s.monitor.pixels(settings.push_dp).max(1) as f32))
            .min(1.),
        )
    }
    pub fn reset(&mut self) {
        self.sample = None;
    }
    pub fn push(
        &mut self,
        seam: Seam,
        peer: u128,
        delta: i32,
        now: std::time::Instant,
        settings: &EdgeSettings,
    ) -> bool {
        use std::time::Duration;
        let previous = self.sample.filter(|(s, p, _, last, _)| {
            *s == seam && *p == peer && now.duration_since(*last) <= Duration::from_millis(300)
        });
        if delta <= 0 {
            self.sample = previous.filter(|_| delta >= -seam.monitor.pixels(2));
            return false;
        }
        let (_, _, first, _, total) = previous.unwrap_or((seam, peer, now, now, 0));
        let total = total.saturating_add(delta);
        self.sample = Some((seam, peer, first, now, total));
        !settings.resistance
            || (now.duration_since(first) >= Duration::from_millis(u64::from(settings.dwell_ms))
                && total >= seam.monitor.pixels(settings.push_dp))
    }
}

pub fn number(side: Side) -> u8 {
    match side {
        Side::Left => 0,
        Side::Right => 1,
        Side::Top => 2,
        Side::Bottom => 3,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Seam {
    pub monitor: Monitor,
    pub side: Side,
    low: i32,
    high: i32,
}

impl Seam {
    pub fn encode(self, along: i32) -> u16 {
        let span = i64::from(self.high - self.low);
        (i64::from(along.clamp(self.low, self.high) - self.low) * 65535 / span) as u16
    }

    pub fn full_position(self, along: i32) -> u16 {
        let (_, _, start, end) = axes(self.side, self.monitor.rect);
        let length = i64::from((end - start - 1).max(1));
        let relative = i64::from(along - start).clamp(0, length);
        ((relative * 65535 + length / 2) / length) as u16
    }

    pub fn display_position(monitor: Monitor, side: Side, position: u16) -> (i32, i32) {
        let (_, _, low, end) = axes(side, monitor.rect);
        Self {
            monitor,
            side,
            low,
            high: end - 1,
        }
        .restore(position)
    }

    pub fn restore(self, position: u16) -> (i32, i32) {
        let along = self.low
            + ((i64::from(self.high - self.low) * i64::from(position) + 32767) / 65535) as i32;
        let m = self.monitor.rect;
        let inset = self.monitor.pixels(8).max(1);
        match self.side {
            Side::Left => (m.x + inset, along),
            Side::Right => (m.x + m.width - 1 - inset, along),
            Side::Top => (along, m.y + inset),
            Side::Bottom => (along, m.y + m.height - 1 - inset),
        }
    }
}

fn axes(side: Side, r: Rect) -> (i32, i32, i32, i32) {
    match side {
        Side::Left | Side::Right => (r.x, r.x + r.width, r.y, r.y + r.height),
        Side::Top | Side::Bottom => (r.y, r.y + r.height, r.x, r.x + r.width),
    }
}

pub fn selected_monitor<T>(
    monitors: &[(String, T)],
    preferred: Option<&str>,
    primary: &str,
) -> Option<usize> {
    preferred
        .and_then(|id| {
            monitors
                .iter()
                .position(|(name, _)| name.eq_ignore_ascii_case(id))
        })
        .or_else(|| monitors.iter().position(|(name, _)| name == primary))
}

pub fn arranged_seam(
    nodes: &[(String, Monitor)],
    monitors: &[Monitor],
    primary: Option<&str>,
    settings: &EdgeSettings,
    layout: &keyarc_core::topology::Topology,
    point: (i32, i32),
) -> Option<(Seam, keyarc_core::topology::Destination)> {
    use keyarc_core::topology::PRIMARY_DISPLAY;
    let mut edge = settings.clone();
    [Side::Left, Side::Right, Side::Top, Side::Bottom]
        .into_iter()
        .find_map(|side| {
            edge.side = side;
            let (seam, along) = sample(monitors, &edge, point)?;
            let (node, _) = nodes.iter().find(|(_, monitor)| *monitor == seam.monitor)?;
            let position = seam.full_position(along);
            let target = layout.route(node, side, position).or_else(|| {
                (primary == Some(node.as_str()))
                    .then(|| layout.route(PRIMARY_DISPLAY, side, position))
                    .flatten()
            })?;
            Some((seam, target))
        })
}

pub fn sample(
    monitors: &[Monitor],
    settings: &EdgeSettings,
    point: (i32, i32),
) -> Option<(Seam, i32)> {
    let side = settings.side;
    let low_side = matches!(side, Side::Left | Side::Top);
    let (normal, along) = match side {
        Side::Left | Side::Right => point,
        Side::Top | Side::Bottom => (point.1, point.0),
    };
    monitors.iter().find_map(|&monitor| {
        let (near, far, start, finish) = axes(side, monitor.rect);
        let distance = if low_side {
            normal - near
        } else {
            far - 1 - normal
        };
        let corner = monitor.pixels(settings.corner_dp);
        let mut low = start + corner;
        let mut high = finish - 1 - corner;
        if !(0..=monitor.pixels(4)).contains(&distance) || along < low || along > high {
            return None;
        }
        for other in monitors.iter().filter(|other| **other != monitor) {
            let (a, b, c, d) = axes(side, other.rect);
            let covers = if low_side {
                a < near && near <= b
            } else {
                a <= far && far < b
            };
            if covers {
                if (c..d).contains(&along) {
                    return None;
                }
                if d <= along {
                    low = low.max(d);
                }
                if c > along {
                    high = high.min(c - 1);
                }
            }
        }
        (high > low).then_some((
            Seam {
                monitor,
                side,
                low,
                high,
            },
            along,
        ))
    })
}

/// Windows supplies pixel rectangles in one desktop coordinate space. Anchor
/// the DIP arrangement to the primary, then place touching neighbors along
/// the same boundary. Each display keeps its own DIP dimensions.
pub fn logical_rects(monitors: &[Monitor], primary: usize) -> Vec<Rect> {
    let mut logical: Vec<_> = monitors
        .iter()
        .map(|monitor| {
            let info = monitor.metadata(1, 1);
            Rect {
                x: monitor.rect.x,
                y: monitor.rect.y,
                width: info.logical_width as i32,
                height: info.logical_height as i32,
            }
        })
        .collect();
    if primary >= monitors.len() {
        return logical;
    }
    let mut placed = vec![false; monitors.len()];
    placed[primary] = true;
    let mut queue = vec![primary];
    let scale = |px: i32, dpi: u32| (f64::from(px) * 96.0 / f64::from(dpi.max(1))).round() as i32;
    while let Some(index) = queue.pop() {
        let parent = monitors[index];
        let a = parent.rect;
        let origin = logical[index];
        for (other, monitor) in monitors.iter().enumerate() {
            if placed[other] {
                continue;
            }
            let b = monitor.rect;
            let child = logical[other];
            let overlap_y = a.y.max(b.y);
            let overlap_x = a.x.max(b.x);
            let position = if overlap_y < (a.y + a.height).min(b.y + b.height)
                && (a.x + a.width == b.x || b.x + b.width == a.x)
            {
                let x = if a.x + a.width == b.x {
                    origin.x + origin.width
                } else {
                    origin.x - child.width
                };
                let y = origin.y + scale(overlap_y - a.y, parent.dpi)
                    - scale(overlap_y - b.y, monitor.dpi);
                Some((x, y))
            } else if overlap_x < (a.x + a.width).min(b.x + b.width)
                && (a.y + a.height == b.y || b.y + b.height == a.y)
            {
                let x = origin.x + scale(overlap_x - a.x, parent.dpi)
                    - scale(overlap_x - b.x, monitor.dpi);
                let y = if a.y + a.height == b.y {
                    origin.y + origin.height
                } else {
                    origin.y - child.height
                };
                Some((x, y))
            } else {
                None
            };
            if let Some((x, y)) = position {
                logical[other].x = x;
                logical[other].y = y;
                placed[other] = true;
                queue.push(other);
            }
        }
    }
    for (index, monitor) in monitors
        .iter()
        .enumerate()
        .filter(|(index, _)| !placed[*index])
    {
        let primary = monitors[primary];
        logical[index].x = scale(monitor.rect.x - primary.rect.x, primary.dpi) + primary.rect.x;
        logical[index].y = scale(monitor.rect.y - primary.rect.y, primary.dpi) + primary.rect.y;
    }
    logical
}

#[cfg(test)]
mod tests {
    use super::*;
    use keyarc_core::config::Config;

    #[test]
    fn arranged_windows_seams_use_pixels_and_survive_only_the_same_stable_monitor() {
        use keyarc_core::topology::{Link, RemoteNode, Topology};
        let high = Monitor {
            rect: Rect {
                x: -3840,
                y: 0,
                width: 3840,
                height: 2160,
            },
            dpi: 192,
        };
        let main = Monitor {
            rect: Rect {
                x: 0,
                y: 0,
                width: 1920,
                height: 1080,
            },
            dpi: 96,
        };
        let monitors = [high, main];
        let main_node = "display:main".to_owned();
        let high_node = "display:hi-dpi".to_owned();
        let original = [(high_node.clone(), high), (main_node.clone(), main)];
        let unrecognized = [
            ("display:different".into(), high),
            (main_node.clone(), main),
        ];
        let nodes = (1..=2)
            .map(|i| format!("peer:00000000-0000-0000-0000-{i:012}"))
            .collect::<Vec<_>>();
        let layout = Topology {
            remote_nodes: nodes
                .iter()
                .enumerate()
                .map(|(i, id)| RemoteNode {
                    id: id.clone(),
                    rect: [-3840, i as i32 * 800, 1920, 800],
                })
                .collect(),
            links: nodes
                .iter()
                .enumerate()
                .map(|(i, id)| Link {
                    from: high_node.clone(),
                    from_side: Side::Left,
                    from_span: if i == 0 {
                        [3000, 28000]
                    } else {
                        [32000, 60000]
                    },
                    to: id.clone(),
                    to_side: Side::Right,
                    to_span: [5000, 60000],
                    bidirectional: true,
                })
                .collect(),
        };
        layout.validate().unwrap();
        let settings = Config::default().edge;
        let lookup = |nodes: &[(String, Monitor)], point| {
            arranged_seam(
                nodes,
                &monitors,
                Some(&main_node),
                &settings,
                &layout,
                point,
            )
        };
        assert_eq!(lookup(&original, (-3837, 500)).unwrap().1.node, nodes[0]);
        assert_eq!(lookup(&original, (-3837, 1500)).unwrap().1.node, nodes[1]);
        assert!(lookup(&unrecognized, (-3837, 500)).is_none());
        assert_eq!(lookup(&original, (-3837, 500)).unwrap().1.node, nodes[0]);
        assert_eq!(
            Seam::display_position(high, Side::Left, 32768),
            (-3824, 1080)
        );

        assert_eq!(
            selected_monitor(&original, Some(&main_node), &main_node),
            Some(1)
        );
        let switched = selected_monitor(&original, Some(&high_node), &main_node).unwrap();
        assert_eq!(original[switched].1.metadata(8, 2).logical_width, 1920);
        assert_eq!(original[switched].1.metadata(8, 2).scale_percent, 200);
        assert_eq!(
            selected_monitor(&unrecognized, Some(&high_node), &main_node),
            Some(1)
        );
    }

    #[test]
    fn monitor_metadata_and_seam_use_the_same_dpi() {
        let left = Monitor {
            rect: Rect {
                x: -3840,
                y: 0,
                width: 3840,
                height: 2160,
            },
            dpi: 192,
        };
        let right = Monitor {
            rect: Rect {
                x: 0,
                y: 0,
                width: 1920,
                height: 1080,
            },
            dpi: 96,
        };
        let info = left.metadata(7, 2);
        assert_eq!(
            (info.logical_width, info.logical_height, info.scale_percent),
            (1920, 1080, 200)
        );
        assert_eq!(
            (
                info.physical_width,
                info.physical_height,
                info.display_count
            ),
            (3840, 2160, 2)
        );
        let logical = logical_rects(&[left, right], 1);
        assert_eq!(
            (logical[0].x, logical[0].width, logical[1].x),
            (-1920, 1920, 0)
        );
        let settings = Config::default().edge;
        assert!(sample(&[left, right], &settings, (-1, 100)).is_none());
        assert!(sample(&[left, right], &settings, (-1, 2140)).is_none());
        let (seam, along) = sample(&[left, right], &settings, (-3, 1500)).unwrap();
        assert_eq!(
            return_point(
                &[left, right],
                (-3, 1500),
                Some(seam),
                Some(seam.encode(along))
            ),
            Some((-17, 1500))
        );
        assert_eq!(
            return_point(&[left, right], (-3, 1500), Some(seam), None),
            Some((-1920, 1080))
        );
        let mut pressure = Pressure::default();
        let start = std::time::Instant::now();
        for (ms, x, y, dx, fire) in [
            (0, -1, 1500, 8, false),
            (65, -5, 1506, -2, false),
            (92, -4, 1516, 0, false),
            (124, -1, 1517, 8, true),
        ] {
            let (edge, _) = sample(&[left, right], &settings, (x, y)).unwrap();
            assert_eq!(
                pressure.push(
                    edge,
                    0,
                    dx,
                    start + std::time::Duration::from_millis(ms),
                    &settings
                ),
                fire
            );
        }
        assert_eq!(pressure.peer(), Some(0));
        pressure.reset();
        assert_eq!(pressure.peer(), None);
    }

    #[test]
    fn emergency_prevents_reactivation_until_a_new_acquisition() {
        let route = CaptureRoute::default();
        assert!(!route.activate(3));
        route.prepare();
        assert!(route.activate(3));
        assert_eq!(route.generation(), 3);
        route.revoke();
        assert!(!route.activate(3));
        assert!(!route.activate(4));
        assert_eq!(route.generation(), 0);
        route.prepare();
        assert!(route.activate(4));
        assert_eq!(route.generation(), 4);
    }

    #[test]
    fn receiver_motion_uses_dips_rolling_time_and_lease_identity() {
        assert!(!physical_raw(0, 0));
        assert!(!physical_raw(1, EXTRA_INFO as u32));
        assert!(physical_raw(1, 0));
        let mut m = LocalMotion::default();
        assert!(!m.moved(0, 0, 96, None, (100, 0)));
        assert!(!m.moved(1, 0, 192, None, (10, 0)));
        assert!(!m.moved(1, 250, 192, None, (20, 0)));
        assert!(!m.moved(1, 401, 192, None, (-18, 0)));
        assert!(m.moved(1, 450, 192, None, (6, 8)));
        assert!(!m.moved(2, 451, 96, None, (23, 0)));
        assert!(!m.moved(2, 852, 96, None, (1, 0)));
        assert!(!m.moved(3, 853, 96, Some(2), (900, 800)));
        assert!(m.moved(3, 854, 96, Some(2), (900, 824)));
    }

    #[test]
    fn physical_sides_and_injected_events_are_distinct() {
        assert_eq!(physical_key(0x1d, false), Some(0xe0));
        assert_eq!(physical_key(0x1d, true), Some(0xe4));
        assert_eq!(physical_key(0x138, false), None);
        assert!(accepts_event(1, 0x10, 0));
        assert!(!accepts_event(0x10, 0x10, 0));
        assert!(!accepts_event(0, 0x10, EXTRA_INFO));
    }
}
