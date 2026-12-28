// Header-only shim: exposes the KestrelGitBlood binary target's C API
// as the CKestrelGitBlood Clang module. Two binary targets cannot both
// ship a module.modulemap into SwiftPM's shared include directory, so
// the Blood xcframework ships the header only and this target carries
// the module map (same pattern as CTreeSitter).
#include "kestrel_git.h"
