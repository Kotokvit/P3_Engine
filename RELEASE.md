# P³ Engine Release Process

## Requirements

- Zig 0.14.0
- Linux environment for the supported release build
- Git tag following semantic versioning, for example `v1.0.0`

## Local validation

```bash
zig build release --summary all
zig build arena-bench
zig build closed-loop
zig build race-bench
zig build obj-demo
./zig-out/bin/p3-engine --version
./zig-out/bin/p3-engine --help
```

## Publishing

1. Update `build.zig.zon`, `ENGINE_VERSION`, `CHANGELOG.md`, and `README.md` to the same version.
2. Run `zig build release --summary all` and confirm no failures.
3. Commit the release changes.
4. Create and push an annotated tag:

```bash
git tag -a v1.0.0 -m "P³ Engine 1.0.0"
git push origin v1.0.0
```

The `release.yml` workflow builds and attaches Linux release artifacts to the GitHub Release.
