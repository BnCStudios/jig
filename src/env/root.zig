//! env: the pinned tools of a project, in any language, without root or images.
//!
//! `env.zon` names each tool with a version and, for each platform, an archive and
//! its SHA-256. `jig-env sync` unpacks them into the data directory of the user, and
//! puts launchers into `.jig-env/bin` next to the manifest.

/// What `env.zon` can say, and what makes it invalid.
pub const manifest = @import("manifest.zig");
/// Unpacks one verified archive, and lists what came out of it.
pub const unpack = @import("unpack.zig");
/// The store of tools, the launchers of a project, and the check of both.
pub const hydrate = @import("hydrate.zig");

test {
    _ = manifest;
    _ = unpack;
    _ = hydrate;
}
