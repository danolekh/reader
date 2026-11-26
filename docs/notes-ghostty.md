ghostty has its own embedding API
embedding means putting one program inside another
when you embed a library, your app becomes the "host"
so the embedding API over which a "host" can call ghostty's lib - is the C interface (.h header)
the real implementation lives in src/apprt/embedded.zig
there are 4 opaque types defined in header file
typedef void\* ghostty_app_t;
opaque type is a handle to something whose internal structure is deliberately hidden from you
every resource created using the embedding API
using \_new function, has respective \_free function
live implementation of the embedding API lives in apprt/embedded.zig
for this zig code to become something that Xcode/Swift can consume, it goes through build -> package -> link pipeline
here is the pipeline:
the main file for the C API is located at src/main_c.zig
important that main_c file @imports the modules that contain export fns, that forces the compiler to emit those symbols into the library

# Compile it into a library: b.addLibrary

```zig
const lib = b.addLibrary(.{
    .root_source_file = b.path("src/main_c.zig"),
    .linkage = .static,   // (also a .dynamic variant)
    // ...
});
```

addLibrary is what turns Zig into a linkable artifact. It compiles the entire core (Book-equivalent, the
embedded.zig exports, everything) into:

- a static library libghostty.a (machine code baked into the consumer), or
- a shared library .dylib/.so (loaded at runtime)..

the export fns become C-callable symbols inside that .a. This is the artifact Swift will ultimately link against. (zig build with addExecutatble would give you a runnable binary; addLibrary gives you something other programs link.)

# The header is the hand-written contract: include/ghostty.h

The .a contains the code, but the consumer's compiler needs to know the signatures. That's the .h:

```c
typedef void* ghostty_app_t;
ghostty_app_t ghostty_app_new(const ghostty_runtime_config_s*, ...);
void ghostty_app_free(ghostty_app_t);
```

Ghostty hand-writes this header and keeps it in sync with the Zig exports by hand. (Zig can emit headers with -femit-h, but it's unreliable, so real projects hand-maintain them.) Ghostty guards against drift with a test that compiles the header against the lib (build.zig:358 — "Verify our internal libghostty header"). You'll do the same: hand-write reader.h, and ideally a test that it matches.

# The module map turns the header into a Swift module: include/module.modulemap

This tiny file is the bit that makes import GhosttyKit possible:

```modulemap
module GhosttyKit {
  umbrella header "ghostty.h"
  export \*
}
```

Swift can't #include raw C headers — it imports modules. A module map tells Clang "this header is a module named GhosttyKit." Once mapped, Swift does import GhosttyKit and every C function/type in the header shows up as a Swift API automatically. (You saw import GhosttyKit at the top of the macOS Swift files — this is what makes that line work.)

# Xcode links it; Swift calls it

The Xcode project references the bundle (verified in project.pbxproj):

GhosttyKit.xcframework in Frameworks ... path = GhosttyKit.xcframework;

So when Xcode builds the app, it links the static lib inside the xcframework and exposes the GhosttyKit module. Swift then just:

import GhosttyKit
let app = ghostty_app_new(&config, ...) // calling your Zig code

That's the full journey: export fn → addLibrary → .a → (header + modulemap) → xcframework → Xcode link → import in Swift.
