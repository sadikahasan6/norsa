//! Library and compatibility version strings.
//!
//! Both are static dotted triples with no allocation.

const std = @import("std");

/// This library's own release version.
pub const sqliteVersion = "0.0.1";
/// Upstream SQLite version whose behavior/file format is targeted.
pub const sqliteEngineVersion = "3.54.0";
