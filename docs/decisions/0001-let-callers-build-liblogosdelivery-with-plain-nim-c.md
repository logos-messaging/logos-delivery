# ADR-0001: Let callers build liblogosdelivery with plain `nim c`

## Context and Problem Statement

liblogosdelivery is a C library that embedders build from source: [status-go](https://github.com/status-im/status-go) for the Status App, the Go bindings ([logos-delivery-go-bindings](https://github.com/logos-messaging/logos-delivery-go-bindings)), and the Logos Core delivery module ([logos-delivery-module](https://github.com/logos-co/logos-delivery-module)) through this repository's Nix package. Since [#3798](https://github.com/logos-messaging/logos-delivery/pull/3798), logos-delivery is a Nimble package: its manifest, now `logos_delivery.nimble`, declares its requirements, `nimble.lock` pins them, and nimbus-build-system and the vendored package submodules are gone.

Embedders first built the library through Nimble tasks that the package shipped (`nimble liblogosdelivery` and per-platform tasks, [#4137](https://github.com/logos-messaging/logos-delivery/pull/4137) and [#4504](https://github.com/logos-messaging/logos-delivery/pull/4504)). That moved the embedders' concerns into the library:
- Android NDK discovery and iOS SDK flags.
- Rebuilding `nat_traversal`'s archives, and writing stub tests into [nim-leopard](https://github.com/logos-storage/nim-leopard), inside the installed packages.
- A fixed memory manager and log level.
- The repository's root `config.nims`, installed with the package so that it reached the caller's build.

[nim-sds](https://github.com/logos-messaging/nim-sds) and [nim-token-lists](https://github.com/status-im/nim-token-lists) had their own tasks, each with different knobs. status-go had to learn every one of them. The libraries were also built with different compilers and flags (refc in one, ORC in another), even though they end up in one process. The Status App's move from nimbus-build-system to Nimble ([status-app#19907](https://github.com/status-im/status-app/issues/19907)) was the point at which one approach for all of them was settled.

## Decision

liblogosdelivery is built like any other Nim library. The caller compiles its entry module with plain `nim c`, against the caller's own Nimble resolution. The package ships no build tasks for it.

The library's build contract has three parts:
- **Entry module:** `library/liblogosdelivery.nim`.
- **Public headers:** `library/*.h`, and the headers [nim-ffi](https://github.com/logos-messaging/nim-ffi) writes into `generated/`, which `liblogosdelivery.h` includes as `generated/logosdelivery.h`, so the directory above `generated/` is on the consumer's include path. The generated headers include `<tinycbor/cbor.h>`, so a C consumer compiles against TinyCBOR, which nim-ffi vendors, and links it.
- **C API prefix:** `logosdelivery_`. Every supported function carries it. The unsupported `waku_*` kernel functions ([#3851](https://github.com/logos-messaging/logos-delivery/issues/3851)) are exported too.

`library/config.nims`, next to the entry, is the library's default configuration. It holds what the library is and what its code needs: threads, `--deepcopy:on`, no main, the generated header and `nimMainPrefix`, the nim-ffi C bindings, the feature defines and warning switches, the chronicles sinks per OS, and the Android C++ runtime. Nim reads this file even under `--skipParentCfg`, and the caller's flags come later, so they win. Additive switches such as `--passL` add to the library's instead of replacing them, so a caller cannot drop the Android C++ runtime the library links (`-lc++_static -lc++abi`). Unless the caller passes `-d:ffiOutputDir`, the generated header goes to `<nimcache>/generated`, so nothing is written into a read-only installed package. The root `config.nims` is not part of the contract and is not installed.

A caller builds the library like this, with the `--path` entries taken from its own `nimble.paths`:

```sh
nim c --skipParentCfg --noNimblePath <app> <target> <policy> <rln> --path:<deps> \
  --nimcache:<out>/nimcache -o:<out>/<lib> <pkg>/library/liblogosdelivery.nim
```

The caller owns:
- **The target and toolchain:** OS and CPU, the CPU baseline, the NDK or SDK compiler, and `-fPIC`. `--passC` does not reach Leopard-RS, so every caller also passes `LeopardCmakeFlags`, native builds included. Without them, Leopard-RS adds `-march=native` and is built without `-fPIC` unless the toolchain defaults to it.
- **The policy:** `--mm`, `--opt`, `-d:release` and the log level.
- **RLN:** either `-d:disable_rln` or a link against librln.
- **The link:** `--app:lib` or `--app:staticlib`. A static archive holds only the Nim objects, so a static consumer links libleopard and the C++ runtime itself. When several Nim runtimes share one image, the caller seals the archive: it keeps the prefixes it calls global, `logosdelivery_*` and `waku_*` if it uses the kernel API, and hides everything else. Only the caller knows what shares its link. status-go does this for the Status App.

`nimble.lock` pins only this repository's own builds: Make and CI, with `nix/deps.nix` checked against it. A dependent resolves `logos_delivery.nimble` from its own root, and the dependent's lock decides what ships. When two packages pin different commits of a dependency by name, Nimble keeps the root's pin; a URL pin does not always hold against a name requirement (see the chronos pin in `logos_delivery.nimble`). PR CI installs from our lock, so it does not prove that a dependent can still resolve the manifest. For PRs that change the manifest, `consumer-break-check` ([#4461](https://github.com/logos-messaging/logos-delivery/pull/4461)) and `lock-break-check` ([#4462](https://github.com/logos-messaging/logos-delivery/pull/4462)) cover that.

This repository's Makefile, CI and Nix package are callers like any other. They run the same `nim c` with the flags they used before, and they also load the root `config.nims` as a parent configuration.

We accept these costs:
- Every caller repeats the target recipe: Android NDK, iOS SDK, Leopard-RS flags and the librln link.
- The library does not reject a policy it was not tested under. The policy is the caller's choice.
- A static consumer must link libleopard and the C++ runtime, and seal the archive when it shares an image.
- A dependent's resolution does not see our lock, so it pins at its root what our manifest cannot hold. Leopard-RS is one: without a root pin at the revision of [nim-leopard#34](https://github.com/logos-storage/nim-leopard/pull/34), [nim-segmentation](https://github.com/logos-messaging/nim-segmentation)'s older pin wins and Leopard-RS fails to configure. The resolution checks do not catch this, since they do not build the library.

Out of scope:
- Compiling all of an application's Nim code into one Nim runtime.
- The prebuilt artifacts that `release-assets.yml` publishes. They remain a convenience, not the integration path.

## Alternatives Considered

- **Nimble build tasks in the package** ([#4137](https://github.com/logos-messaging/logos-delivery/pull/4137), [#4504](https://github.com/logos-messaging/logos-delivery/pull/4504)). Dependents get one command, but the tasks carry each target's toolchain knowledge, write into installed packages and fix the policy, and every library's tasks differ. [#4744](https://github.com/logos-messaging/logos-delivery/pull/4744) replaced them.
- **Build from a clone with this repository's Makefile**, as status-go used to build nim-sds. This uses our lock and flags instead of the embedder's resolution and policy, so the embedder cannot build all of its Nim libraries with one compiler and one policy. It also needs a second checkout outside the package manager.
- **Ship prebuilt binaries as the integration path.** Embedders would need no Nim toolchain, but the target set, policy and Nim version would be fixed. Sealing also needs Leopard-RS's archive from the same compile, which the prebuilt static archive leaves out.
- **The library seals its own archive**, as nim-sds did on Mach-O. This assumes the archive will share a link with another Nim runtime, and it duplicates one recipe in every library. Rejected: only the linker of the final image knows what shares it.
- **Toolchain defaults in `library/config.nims`**, for example the NDK compiler taken from `ANDROID_NDK_ROOT`. A hand-typed `nim c --os:android` would work, but target knowledge would then live in every library as well as in every caller.
- **One Nim runtime per process**, with the embedder compiling all of its Nim code in one compile. This gives a smaller binary and one memory manager. It is not pursued for now, because Logos Core modules ship as separately built images.

## More Information

- Nimble migration of this repository: [#3798](https://github.com/logos-messaging/logos-delivery/pull/3798). Build tasks for dependents: [#4137](https://github.com/logos-messaging/logos-delivery/pull/4137), [#4504](https://github.com/logos-messaging/logos-delivery/pull/4504). Plain `nim c`: [#4744](https://github.com/logos-messaging/logos-delivery/pull/4744). Resolution checks: [#4461](https://github.com/logos-messaging/logos-delivery/pull/4461), [#4462](https://github.com/logos-messaging/logos-delivery/pull/4462). Leopard-RS without test executables: [nim-leopard#34](https://github.com/logos-storage/nim-leopard/pull/34).
- The same contract is used by nim-sds ([nim-sds#115](https://github.com/logos-messaging/nim-sds/pull/115), which still keeps a convenience `libsds` task) and by nim-token-lists ([nim-token-lists#26](https://github.com/status-im/nim-token-lists/pull/26)).
- Callers:
  - status-go builds and seals the library ([status-go#8045](https://github.com/status-im/status-go/pull/8045)), and links it into every Go build, keeping `logosdelivery_*` and `waku_*` global for the Go bindings ([status-go#7731](https://github.com/status-im/status-go/pull/7731)).
  - The Go bindings build their library this way: [sds-go-bindings](https://github.com/logos-messaging/sds-go-bindings) builds nim-sds ([sds-go-bindings#37](https://github.com/logos-messaging/sds-go-bindings/pull/37)), and logos-delivery-go-bindings builds liblogosdelivery ([logos-delivery-go-bindings#156](https://github.com/logos-messaging/logos-delivery-go-bindings/pull/156)).
- How the Status App resolves, builds and links its Nim libraries is proposed as status-app ADR-0010 in [status-app#23295](https://github.com/status-im/status-app/pull/23295).
- Revisit if Logos Core offers a way to compile Nim modules into one host runtime, or if the target recipe duplicated across callers starts to drift.
