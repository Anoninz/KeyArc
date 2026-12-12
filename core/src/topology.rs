//! Logical screen placement and normalized, directed input seams.

use crate::config::{Side, invalid};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    io,
};
use uuid::Uuid;

pub const PRIMARY_DISPLAY: &str = "display:primary";
pub const MAX_LINKS: usize = 64;

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Topology {
    pub remote_nodes: Vec<RemoteNode>,
    pub links: Vec<Link>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct RemoteNode {
    pub id: String,
    pub rect: [i32; 4],
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Link {
    pub from: String,
    pub from_side: Side,
    pub from_span: [u16; 2],
    pub to: String,
    pub to_side: Side,
    pub to_span: [u16; 2],
    pub bidirectional: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Destination {
    pub node: String,
    pub side: Side,
    pub position: u16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct EdgeBand {
    pub edge: u8,
    pub span: [u16; 2],
}

pub fn peer_id(node: &str) -> Option<Uuid> {
    node.strip_prefix("peer:")
        .and_then(|value| Uuid::parse_str(value).ok())
        .filter(|id| !id.is_nil() && format!("peer:{id}") == node)
}

pub fn valid_display(node: &str) -> bool {
    node.strip_prefix("display:")
        .is_some_and(|id| !id.is_empty() && id.len() <= 256 && !id.chars().any(char::is_control))
}

impl Side {
    pub fn opposite(self) -> Self {
        match self {
            Self::Left => Self::Right,
            Self::Right => Self::Left,
            Self::Top => Self::Bottom,
            Self::Bottom => Self::Top,
        }
    }

    pub fn edge(self) -> u8 {
        match self {
            Self::Left => 0,
            Self::Right => 1,
            Self::Top => 2,
            Self::Bottom => 3,
        }
    }

    pub fn from_edge(edge: u8) -> Option<Self> {
        [Self::Left, Self::Right, Self::Top, Self::Bottom]
            .get(usize::from(edge))
            .copied()
    }
}

impl Topology {
    pub fn uses_legacy_edge(&self) -> bool {
        self.remote_nodes.is_empty() && self.links.is_empty()
    }

    pub fn legacy(peer: Uuid, side: Side) -> Self {
        let id = format!("peer:{peer}");
        let (x, y) = match side {
            Side::Left => (-1600, 0),
            Side::Right => (1920, 0),
            Side::Top => (0, -900),
            Side::Bottom => (0, 1080),
        };
        Self {
            remote_nodes: vec![RemoteNode {
                id: id.clone(),
                rect: [x, y, 1600, 900],
            }],
            links: vec![Link {
                from: PRIMARY_DISPLAY.into(),
                from_side: side,
                from_span: [0, u16::MAX],
                to: id,
                to_side: side.opposite(),
                to_span: [0, u16::MAX],
                bidirectional: true,
            }],
        }
    }

    pub fn validate(&self) -> io::Result<()> {
        if self.remote_nodes.len() > 32 || self.links.len() > MAX_LINKS {
            return Err(invalid("topology exceeds its device or seam limit"));
        }
        let mut peers = BTreeSet::new();
        for (index, node) in self.remote_nodes.iter().enumerate() {
            let [x, y, width, height] = node.rect;
            if peer_id(&node.id).is_none()
                || !peers.insert(node.id.as_str())
                || !(-131_072..=131_072).contains(&x)
                || !(-131_072..=131_072).contains(&y)
                || !(1..=65_536).contains(&width)
                || !(1..=65_536).contains(&height)
            {
                return Err(invalid("invalid or duplicate topology device"));
            }
            if self.remote_nodes[..index].iter().any(|other| {
                let [ox, oy, ow, oh] = other.rect;
                x < ox + ow && ox < x + width && y < oy + oh && oy < y + height
            }) {
                return Err(invalid("overlapping topology devices"));
            }
        }

        let mut spans = BTreeMap::<(&str, u8), Vec<[u16; 2]>>::new();
        let mut reachable = BTreeSet::new();
        for link in &self.links {
            let from_display = valid_display(&link.from);
            let to_display = valid_display(&link.to);
            if link.from == link.to
                || (from_display && to_display)
                || (!from_display && !peers.contains(link.from.as_str()))
                || (!to_display && !peers.contains(link.to.as_str()))
                || link.from_side.opposite() != link.to_side
            {
                return Err(invalid("invalid topology seam endpoint"));
            }
            for (id, side, span) in [
                (&link.from, link.from_side, link.from_span),
                (&link.to, link.to_side, link.to_span),
            ] {
                if span[0] >= span[1] {
                    return Err(invalid("empty or reversed topology span"));
                }
                let current = spans.entry((id, side.edge())).or_default();
                if current
                    .iter()
                    .any(|other| other[0] <= span[1] && span[0] <= other[1])
                {
                    return Err(invalid("overlapping topology spans"));
                }
                current.push(span);
                if valid_display(id) {
                    reachable.insert(id.as_str());
                }
            }
        }
        loop {
            let count = reachable.len();
            for link in &self.links {
                if reachable.contains(link.from.as_str()) {
                    reachable.insert(&link.to);
                }
                if link.bidirectional && reachable.contains(link.to.as_str()) {
                    reachable.insert(&link.from);
                }
            }
            if reachable.len() == count {
                break;
            }
        }
        if peers.iter().any(|node| !reachable.contains(node)) {
            return Err(invalid("unreachable topology device"));
        }
        Ok(())
    }

    pub fn bands(&self, node: &str) -> Vec<EdgeBand> {
        self.links
            .iter()
            .filter_map(|link| {
                if link.from == node {
                    Some(EdgeBand {
                        edge: link.from_side.edge(),
                        span: link.from_span,
                    })
                } else if link.bidirectional && link.to == node {
                    Some(EdgeBand {
                        edge: link.to_side.edge(),
                        span: link.to_span,
                    })
                } else {
                    None
                }
            })
            .collect()
    }

    pub fn route(&self, node: &str, side: Side, position: u16) -> Option<Destination> {
        self.links.iter().find_map(|link| {
            let (from, target, target_side, to) = if link.from == node && link.from_side == side {
                (link.from_span, &link.to, link.to_side, link.to_span)
            } else if link.bidirectional && link.to == node && link.to_side == side {
                (link.to_span, &link.from, link.from_side, link.from_span)
            } else {
                return None;
            };
            if !(from[0]..=from[1]).contains(&position) {
                return None;
            }
            let width = u32::from(from[1] - from[0]);
            if width == 0 {
                return None;
            }
            let mapped =
                (u32::from(position - from[0]) * u32::from(to[1] - to[0]) + width / 2) / width;
            Some(Destination {
                node: target.clone(),
                side: target_side,
                position: to[0] + mapped as u16,
            })
        })
    }
}
