//! Classification: what kind of data a file or folder is, and whether
//! space there can plausibly be had back. The single source of truth —
//! the page renders what this says, and (in the cleanup milestone) the
//! policy engine matches against these tags.
//!
//! The idea follows disktree's classify.rs (MIT): a directory's own name
//! announces its kind, children inherit, files inherit unless their own
//! suffix says otherwise. The rule tables are expanded with the paths
//! used by cleaners across platforms (as facts: which folders npm, pip,
//! Xcode and friends actually fill), reimplemented from scratch — no
//! GPL code or data from any cleaner came into this file.
//!
//! Tags, with the risk of auto-deleting them:
//!
//!   cache   regenerable — safe when the policy allows it (LOW)
//!   build   compiler/build output beside its sources — regenerable (LOW)
//!   logs    old text — regenerable (LOW)
//!   deps    installed dependencies beside a manifest — reinstallable (LOW-MEDIUM)
//!   trash   already deleted — emptying is the point (MEDIUM)
//!   models  AI model stores — NEVER a cleanup target, report only
//!   code    source checkouts — report only
//!   docs    documents, downloads — report only
//!   media   pictures, music, video, games — report only
//!   git     version-control stores — report only
//!   other   nothing recognisable — report only
//!
//! The walk that assigns tags lives in main.zig (`classifyTree`): it
//! carries the full path, which the tables here don't need.

const std = @import("std");

pub const Tag = enum(u8) {
    cache = 0,
    build = 1,
    logs = 2,
    deps = 3,
    trash = 4,
    models = 5,
    code = 6,
    docs = 7,
    media = 8,
    git = 9,
    other = 10,

    /// The name the JSON and the page legend use.
    pub fn name(tag: Tag) []const u8 {
        return switch (tag) {
            .cache => "cache",
            .build => "build",
            .logs => "logs",
            .deps => "deps",
            .trash => "trash",
            .models => "models",
            .code => "code",
            .docs => "docs",
            .media => "media",
            .git => "git",
            .other => "other",
        };
    }

    /// Whether an unattended cleanup may delete here when the policy
    /// allows the tag. `models` never: report only. Report-only tags
    /// return false — the policy engine can still reach explicit paths
    /// through `allow path`, which is a deliberate human choice.
    pub fn auto_cleanable(tag: Tag) bool {
        return switch (tag) {
            .cache, .build, .logs => true,
            .deps => true, // reinstallable beside a manifest
            .trash => false, // emptying trash is a deliberate act
            .models, .code, .docs, .media, .git, .other => false,
        };
    }

    pub fn fromInt(value: u8) Tag {
        if (value > @intFromEnum(Tag.other)) {
            return .other;
        }
        return @enumFromInt(value);
    }
};

/// A rule: the name (or name suffix) of a folder, and the tag it gets.
/// The last matching rule wins; tables are ordered most-general first.
const NameRule = struct {
    name: []const u8,
    tag: Tag,
    /// Match only as an exact folder name (false = the folder name may
    /// end with this text, for suffixes like ".dSYM").
    exact: bool = true,
};

const name_rules = [_]NameRule{
    // ── Caches and build output that tools rebuild ──
    .{ .name = ".git", .tag = .git },
    .{ .name = "node_modules", .tag = .deps },
    .{ .name = "bower_components", .tag = .deps },
    .{ .name = "vendor", .tag = .deps, .exact = false },
    .{ .name = "__pycache__", .tag = .build },
    .{ .name = ".pytest_cache", .tag = .build },
    .{ .name = ".mypy_cache", .tag = .build },
    .{ .name = ".ruff_cache", .tag = .build },
    .{ .name = ".tox", .tag = .deps },
    .{ .name = ".nox", .tag = .deps },
    .{ .name = ".venv", .tag = .deps },
    .{ .name = "venv", .tag = .deps },
    .{ .name = ".next", .tag = .build },
    .{ .name = ".nuxt", .tag = .build },
    .{ .name = ".output", .tag = .build },
    .{ .name = ".turbo", .tag = .build },
    .{ .name = ".parcel-cache", .tag = .build },
    .{ .name = ".svelte-kit", .tag = .build },
    .{ .name = ".angular", .tag = .build },
    .{ .name = "DerivedData", .tag = .build },
    .{ .name = ".build", .tag = .build, .exact = false },
    .{ .name = "build", .tag = .build },
    .{ .name = "dist", .tag = .build },
    .{ .name = "target", .tag = .build },
    .{ .name = ".gradle", .tag = .build },
    .{ .name = ".terraform", .tag = .deps },
    .{ .name = ".dart_tool", .tag = .build },
    .{ .name = ".cxx", .tag = .build },
    .{ .name = "Pods", .tag = .deps },
    .{ .name = ".zig-cache", .tag = .build },
    .{ .name = "zig-out", .tag = .build },
    .{ .name = ".expo", .tag = .build },
    .{ .name = "Caches", .tag = .cache, .exact = false },
    .{ .name = "cache", .tag = .cache, .exact = false },
    .{ .name = "caches", .tag = .cache, .exact = false },
    .{ .name = "Cache", .tag = .cache, .exact = false },
    .{ .name = "Code Cache", .tag = .cache },
    .{ .name = "GPUCache", .tag = .cache },
    .{ .name = "GrShaderCache", .tag = .cache },
    .{ .name = "ShaderCache", .tag = .cache },
    .{ .name = "DawnCache", .tag = .cache },
    .{ .name = "DawnGraphiteCache", .tag = .cache },
    .{ .name = "DawnWebGPUCache", .tag = .cache },
    .{ .name = "GraphiteDawnCache", .tag = .cache },
    .{ .name = "component_crx_cache", .tag = .cache },
    .{ .name = "thumbnails", .tag = .cache },
    .{ .name = ".pnpm-store", .tag = .cache },
    .{ .name = "_cacache", .tag = .cache },
    .{ .name = "logs", .tag = .logs, .exact = false },
    .{ .name = "Logs", .tag = .logs, .exact = false },
    .{ .name = "Crashpad", .tag = .logs, .exact = false },
    .{ .name = "Crash Reports", .tag = .logs },
    .{ .name = "CrashDumps", .tag = .logs },
    .{ .name = "DiagnosticReports", .tag = .logs },

    // ── Model stores: report only, never a cleanup target ──
    .{ .name = ".ollama", .tag = .models },
    .{ .name = ".cache/huggingface", .tag = .models },
    .{ .name = "huggingface", .tag = .models },
    .{ .name = "lm-studio", .tag = .models },
    .{ .name = ".lmstudio", .tag = .models },

    // ── Trash ──
    .{ .name = ".Trash", .tag = .trash },
    .{ .name = ".Trashes", .tag = .trash },
    .{ .name = "$Recycle.Bin", .tag = .trash },

    // ── Kinds the page colours and the report mentions ──
    .{ .name = "src", .tag = .code },
    .{ .name = "source", .tag = .code, .exact = false },
    .{ .name = "projects", .tag = .code },
    .{ .name = "Documents", .tag = .docs },
    .{ .name = "Desktop", .tag = .docs },
    .{ .name = "Downloads", .tag = .docs },
    .{ .name = "Pictures", .tag = .media },
    .{ .name = "Photos", .tag = .media },
    .{ .name = "Music", .tag = .media },
    .{ .name = "Movies", .tag = .media },
    .{ .name = "Videos", .tag = .media },
    .{ .name = "Games", .tag = .media },

    // ── Package-manager stores and tool caches beyond the first table ──
    .{ .name = ".m2", .tag = .cache },
    .{ .name = ".npm", .tag = .cache },
    .{ .name = ".yarn", .tag = .cache },
    .{ .name = ".bun", .tag = .cache },
    .{ .name = ".deno", .tag = .cache },
    .{ .name = ".eslintcache", .tag = .cache },
    .{ .name = ".stylelintcache", .tag = .cache },
    .{ .name = "coverage", .tag = .build },
    .{ .name = ".nyc_output", .tag = .build },
    .{ .name = "elm-stuff", .tag = .build },
    .{ .name = "_build", .tag = .build },
    .{ .name = ".stack-work", .tag = .build },
    .{ .name = "Temp", .tag = .cache },
    .{ .name = "INetCache", .tag = .cache },
    .{ .name = ".cargo", .tag = .cache },
};

/// `manifest_names` are the files that prove a folder is a project: a
/// `build` or `target` beside one of them is build output, and without
/// one it's a folder that merely happens to be named that.
pub const manifest_names = [_][]const u8{
    "Cargo.toml",   "package.json",  "go.mod",       "pom.xml",
    "build.gradle", "Makefile",      "CMakeLists.txt", "pyproject.toml",
    "setup.py",     "Gemfile",       "mix.exs",      "composer.json",
    "build.zig",    "meson.build",   "pubspec.yaml", "Package.swift",
};

/// `needs_manifest` tells whether a folder name claims `build` only
/// when a manifest sits beside it. The generic names do; the
/// tool-specific ones (`DerivedData`, `.turbo`) speak for themselves.
pub fn needsManifest(name: []const u8) bool {
    const generic = [_][]const u8{ "build", "target", "dist", "_build" };
    for (generic) |candidate| {
        if (std.mem.eql(u8, name, candidate)) {
            return true;
        }
    }
    return false;
}

/// `isManifest` tells whether `name` is a project manifest — a file, or
/// an Xcode or Visual Studio project folder.
pub fn isManifest(name: []const u8) bool {
    for (manifest_names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) {
            return true;
        }
    }
    return std.mem.endsWith(u8, name, ".xcodeproj") or
        std.mem.endsWith(u8, name, ".xcworkspace") or
        std.mem.endsWith(u8, name, ".sln") or
        std.mem.endsWith(u8, name, ".csproj");
}

/// The marker file that names a cache directory regardless of what the
/// folder is called; see `cacheDirTagged`.
pub const cachedir_tag = "CACHEDIR.TAG";

// ── User-Defined Names ──

/// Folder names the config file adds: `[classify] cache = mycache,
/// scratch` tags those exact names. Empty until `main` loads the file.
pub const UserName = struct { name: []const u8, tag: Tag };

var user_names: []const UserName = &.{};

pub fn setUserNames(names: []const UserName) void {
    user_names = names;
}

/// `userTagFor` answers the tag the config file gives `name`, if any.
/// It wins over the built-in tables.
pub fn userTagFor(name: []const u8) ?Tag {
    for (user_names) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return entry.tag;
        }
    }
    return null;
}

/// File-suffix rules: a *file* whose name ends with these gets the tag
/// regardless of its parent's kind.
const SuffixRule = struct {
    suffix: []const u8,
    tag: Tag,
};

const suffix_rules = [_]SuffixRule{
    .{ .suffix = ".log", .tag = .logs },
    .{ .suffix = ".tmp", .tag = .cache },
    .{ .suffix = ".dSYM", .tag = .build },
};

/// `tagForFolder` is the tag a folder's own name announces, if any.
pub fn tagForFolder(name: []const u8) ?Tag {
    for (name_rules) |rule| {
        if (rule.exact) {
            if (std.mem.eql(u8, name, rule.name)) {
                return rule.tag;
            }
        } else if (std.mem.endsWith(u8, name, rule.name)) {
            return rule.tag;
        }
    }

    return null;
}

/// `tagForFile` is the tag a file's own name announces, if any. A file
/// inherits its parent's kind unless its suffix says otherwise.
pub fn tagForFile(name: []const u8) ?Tag {
    for (suffix_rules) |rule| {
        if (std.mem.endsWith(u8, name, rule.suffix)) {
            return rule.tag;
        }
    }

    return null;
}

/// Whether a tag inherits down to children that announce nothing of
/// their own. `models` inherits hard (everything under a model store is
/// a model); report-only kinds don't reach into children — a `code`
/// checkout containing a `Caches` folder is still a cache.
pub fn inherits(tag: Tag) bool {
    return switch (tag) {
        .models => true,
        .cache, .build, .logs, .deps, .trash => true,
        .code, .docs, .media, .git => true,
        .other => true,
    };
}

/// The names a clean run must never select, even inside an allowed tag.
/// Checked by the cleanup engine against full paths.
pub const never_touch = [_][]const u8{
    "/.ssh/",
    "/.gnupg/",
    "/.ollama/",
    "/.cache/huggingface/",
    "/.cache/lm-studio/",
    "/.config/diskview/",
    "/.cache/diskview/",
    "/Library/Keychains/",
    "Cookies",
    "Login Data",
    "Service Worker/CacheStorage",
    "tdata",
};

/// `neverTouch` tells whether an absolute path is inside a store the
/// cleanup engine refuses regardless of policy — the immune system's
/// data layer, complementing removal.zig's path guards. The store
/// directory named exactly is as untouchable as everything under it:
/// `~/.ollama` itself refuses, not only `~/.ollama/models/…`.
pub fn neverTouch(path: []const u8) bool {
    for (never_touch) |fragment| {
        if (std.mem.indexOf(u8, path, fragment) != null) {
            return true;
        }

        // A fragment like "/.ollama/" also answers for the folder it
        // names — but only at the end of the path, so `~/.ollama2`
        // stays unflagged.
        if (fragment[fragment.len - 1] == '/' and
            std.mem.endsWith(u8, path, fragment[0 .. fragment.len - 1]))
        {
            return true;
        }
    }

    return false;
}

// ── Tests ──

const testing = std.testing;

test "folders announce their tag by name" {
    try testing.expectEqual(Tag.deps, tagForFolder("node_modules").?);
    try testing.expectEqual(Tag.build, tagForFolder("__pycache__").?);
    try testing.expectEqual(Tag.build, tagForFolder("DerivedData").?); // exact name
    try testing.expect(tagForFolder("app.DerivedData") == null); // DerivedData is exact, not a suffix
    try testing.expectEqual(Tag.cache, tagForFolder("Caches").?);
    try testing.expectEqual(Tag.logs, tagForFolder("MyApp.logs").?); // suffix-less rule ends-with
    try testing.expectEqual(Tag.models, tagForFolder(".ollama").?);
    try testing.expectEqual(Tag.trash, tagForFolder(".Trash").?);
    try testing.expectEqual(Tag.git, tagForFolder(".git").?);
    try testing.expect(tagForFolder("my-project") == null);
}

test "files announce by suffix" {
    try testing.expectEqual(Tag.logs, tagForFile("server.log").?);
    try testing.expectEqual(Tag.cache, tagForFile("tmpfile.tmp").?);
    try testing.expect(tagForFile("photo.jpg") == null);
}

test "never touch catches stores inside deeper paths" {
    try testing.expect(neverTouch("/home/u/.ollama/models/x"));
    try testing.expect(neverTouch("/home/u/.ollama")); // the store itself
    try testing.expect(neverTouch("/home/u/.config/diskview/policy.conf"));
    try testing.expect(neverTouch("/home/u/.mozilla/firefox/abc/Cookies"));
    try testing.expect(!neverTouch("/home/u/Documents/notes.txt"));
    try testing.expect(!neverTouch("/home/u/.cache/npm/_cacache/x"));
    try testing.expect(!neverTouch("/home/u/.ollama2/lookalike")); // not the store
}

test "every tag exposes a name and risk" {
    const count = @intFromEnum(Tag.other) + 1;
    for (0..count) |value| {
        const tag = Tag.fromInt(@intCast(value));
        try testing.expect(tag.name().len > 0);
        _ = tag.auto_cleanable();
    }
    try testing.expect(Tag.fromInt(200) == .other);
    try testing.expect(!Tag.models.auto_cleanable());
    try testing.expect(Tag.cache.auto_cleanable());
}
