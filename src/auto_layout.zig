//! Compatibility import for compositor hosts; model code lives in desktop_model.
const model = @import("desktop_model").auto_layout;
pub const Floating = @import("desktop_model").Floating;
pub const Box = model.Box;
pub const Gaps = model.Gaps;
pub const Key = model.Key;
pub const Cover = model.Cover;
pub const Member = model.Member;
pub const Axis = model.Axis;
pub const Direction = model.Direction;
pub const Placement = model.Placement;
pub const Split = model.Split;
pub const Node = model.Node;
pub const Tree = model.Tree;
