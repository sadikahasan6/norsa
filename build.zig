//! Build graph for the Norsa toolchain.
//!
//! This file defines the Zig executable, the reusable `ns` module, the test
//! targets, and the install/run steps used to build and verify the framework.
//! It is the entry point for `zig build`, `zig build run`, and `zig build test`.

const std = @import("std");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between debug, safe, fast, and small. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    const package = @import("build.zig.zon");

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", package.version);
    build_options.addOption([]const u8, "favicon", @embedFile("asset/favicon.svg"));
    build_options.addOption([]const u8, "auth_nsn", @embedFile("asset/auth.nsn"));
    build_options.addOption([]const u8, "protected_nsn", @embedFile("asset/protected.nsn"));
    build_options.addOption([]const u8, "data_nsn", @embedFile("asset/data.nsn"));
    build_options.addOption([]const u8, "api_nsn", @embedFile("asset/api.nsn"));
    // The studio header uses the extension's logo. It lives outside the `src`
    // package, where `@embedFile` cannot reach, so it is embedded as an option
    // instead of keeping a second copy of the PNG under `src`.
    build_options.addOption([]const u8, "studio_logo", @embedFile("extension/vsc-ext/logo.png"));
    // Starter library that `ns init` unpacks into `src/lib`: the norsa-components
    // components and Tabler icons. `asset/lib.tar.gz` is the source of truth;
    // the binary carries it without depending on a test/example tree.
    build_options.addOption([]const u8, "lib_archive", @embedFile("asset/lib.tar.gz"));
    // Welcome page written by `ns init`: a single-page feature tour that also
    // links the GitHub repository and credits the author.
    build_options.addOption([]const u8, "welcome_page", @embedFile("asset/welcome.nsn"));
    // Auth demo pages written by `ns init auth`. They are examples, not
    // framework routes; the auth endpoints themselves live in src/auth.zig.
    build_options.addOption([]const u8, "auth_page", @embedFile("asset/auth.nsn"));
    build_options.addOption([]const u8, "protected_page", @embedFile("asset/protected.nsn"));
    // Files `ns build --vercel` writes beside the bundle, so the output folder
    // deploys to Vercel without any other source.
    build_options.addOption([]const u8, "vercel_server_ts", @embedFile("asset/vercel/server.ts"));
    build_options.addOption([]const u8, "vercel_json", @embedFile("asset/vercel/vercel.json"));
    build_options.addOption([]const u8, "vercel_gitignore", @embedFile("asset/vercel/gitignore"));

    // The standalone production server. It is compiled once, here, as a small
    // release binary and embedded into `ns`; a project's `ns build --binary`
    // writes those bytes out without needing Zig installed. Using
    // ReleaseSmall keeps the copyable server as small as the target allows.
    const standalone_module = b.createModule(.{
        .root_source_file = b.path("src/standalone.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });
    const standalone = b.addExecutable(.{
        .name = "norsa-server",
        .root_module = standalone_module,
    });
    b.installArtifact(standalone);

    // Optional code signing for the standalone server when building for
    // Windows with a certificate. Activated by NORSA_SIGN_CERT; otherwise
    // the unsigned binary is embedded as before.
    const sign_cert = b.graph.environ_map.get("NORSA_SIGN_CERT");
    const sign_password = b.graph.environ_map.get("NORSA_SIGN_PASSWORD");
    const sign_tool = b.graph.environ_map.get("NORSA_SIGN_TOOL");
    const sign_timestamp = b.graph.environ_map.get("NORSA_TIMESTAMP_URL");
    const is_windows_target = target.result.os.tag == .windows;
    var standalone_bin_lp = standalone.getEmittedBin();
    // An empty variable counts as unset: a CI job forwards `${{ secrets.… }}`
    // even when the secret is not configured, and osslsigncode would then be
    // handed an empty certificate path and fail the build.
    if (is_windows_target and sign_cert != null and sign_cert.?.len > 0) {
        const tool_name = sign_tool orelse "osslsigncode";
        const sign_cmd = b.addSystemCommand(&.{tool_name});
        sign_cmd.addArgs(&.{ "sign", "-pkcs12", sign_cert.?, "-pass", sign_password orelse "", "-n", "Norsa", "-i", "https://github.com/sadikahasan6/norsa", "-t", sign_timestamp orelse "http://timestamp.digicert.com", "-in" });
        _ = sign_cmd.addFileArg(standalone.getEmittedBin());
        sign_cmd.addArg("-out");
        standalone_bin_lp = sign_cmd.addOutputFileArg("norsa-server-signed.exe");
    }

    // Copy the compiled server next to a tiny generated module so the CLI can
    // embed its bytes from inside that module's package. This keeps the
    // generated file out of the source tree and works for any target Zig
    // itself can build.
    const standalone_wf = b.addWriteFiles();
    _ = standalone_wf.addCopyFile(standalone_bin_lp, "norsa-server.bin");
    const standalone_bytes = b.createModule(.{
        .root_source_file = standalone_wf.add(
            "standalone_bytes.zig",
            "pub const bytes = @embedFile(\"norsa-server.bin\");\n",
        ),
        .target = target,
    });

    // Vercel functions run on x86_64 Linux, so `ns build --vercel` writes this
    // copy whatever machine built `ns`. ReleaseSmall plus strip keeps it as
    // short as the target allows.
    const vercel_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .musl,
    });
    const vercel_module = b.createModule(.{
        .root_source_file = b.path("src/standalone.zig"),
        .target = vercel_target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "build_options", .module = build_options.createModule() },
        },
        .strip = true,
    });
    const vercel_server = b.addExecutable(.{
        .name = "norsa-server",
        .root_module = vercel_module,
    });
    const vercel_wf = b.addWriteFiles();
    _ = vercel_wf.addCopyFile(vercel_server.getEmittedBin(), "norsa-server.bin");
    const vercel_bytes = b.createModule(.{
        .root_source_file = vercel_wf.add(
            "vercel_bytes.zig",
            "pub const bytes = @embedFile(\"norsa-server.bin\");\n",
        ),
        .target = target,
    });
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("ns", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "ns",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                .{ .name = "ns", .module = mod },
                .{ .name = "build_options", .module = build_options.createModule() },
                .{ .name = "standalone_bytes", .module = standalone_bytes },
                .{ .name = "vercel_bytes", .module = vercel_bytes },
            },
        }),
    });

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);
    // `.env` is intentionally not installed from `asset/` anymore: projects get
    // their own `.env` from `ns init`, and the CLI falls back to the default
    // port when no `.env` is found.

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // End-to-end check: start the real `ns dev` server in a project with no
    // database configured and confirm it serves a page. The guard lives in
    // dev startup, so a unit test alone would not catch a regression there.
    const dev_no_db = b.addSystemCommand(&.{ "bash", "scripts/test-dev-no-db.sh" });
    dev_no_db.setCwd(b.path("."));
    dev_no_db.addArtifactArg(exe);
    test_step.dependOn(&dev_no_db.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
    // Sync norsa-components components from the single source of truth (site/) to
    // test/ and asset/lib.tar.gz. Run `zig build sync-lib` after editing
    // components; zig build then embeds the refreshed archive.
    const sync_lib_step = b.step("sync-lib", "Sync norsa-components components from site/ to test/ and asset/lib.tar.gz");
    const sync_cmd = b.addSystemCommand(&.{ "bash", "scripts/sync-lib.sh" });
    sync_cmd.setCwd(b.path("."));
    sync_lib_step.dependOn(&sync_cmd.step);
    // The test project under test/ is generated, not checked in: its library
    // copy is synced from site/ (the single source of truth) before the
    // test executables compile and run, so the tree carries one copy.
    mod_tests.step.dependOn(&sync_cmd.step);
    exe_tests.step.dependOn(&sync_cmd.step);
}
