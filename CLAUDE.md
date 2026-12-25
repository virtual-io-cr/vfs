# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Test Commands

```bash
# Run all tests (starts MinIO automatically)
make test

# Run tests without S3 (faster, skips S3-specific tests)
crystal spec

# Run a single spec file
crystal spec spec/providers/memory_spec.cr

# Run a specific test by line number
crystal spec spec/vfs_spec.cr:42

# Format code
crystal tool format

# Check formatting without modifying
crystal tool format --check

# Run linter
ameba

# Run all quality checks (format, lint, test)
make check

# Run benchmarks
make benchmark
```

## S3 Testing with MinIO

```bash
# Start MinIO for S3 tests
make minio-up

# Stop MinIO
make minio-down

# MinIO Console: http://localhost:9001 (minioadmin / minioadmin)
```

## Architecture

VFS provides drop-in replacements for Crystal's `File` and `Dir` classes that can be swapped between different storage backends.

### Core Components

- **`VFS::FileSystem`** (`src/vfs/file_system.cr`) - Main coordinator holding a provider and virtual CWD. Provides `file` and `dir` accessors.

- **`VFS::Provider`** (`src/vfs/provider.cr`) - Abstract base class defining ~14 essential primitives (open, info, delete_file, rename, mkdir, etc.) with ~35+ default implementations built on top.

- **`VFS::FileProxy`** / **`VFS::DirProxy`** (`src/vfs/file_proxy.cr`, `src/vfs/dir_proxy.cr`) - Stateless wrappers that resolve paths and delegate to providers. Accessed via `vfs.file` and `vfs.dir`.

- **`VFS::VirtualFile`** / **`VFS::VirtualDir`** (`src/vfs/virtual_file.cr`, `src/vfs/virtual_dir.cr`) - IO wrapper instances returned by `vfs.file.open()` and `vfs.dir.open()`.

- **`VFS::Context`** (`src/vfs/context.cr`) - Mixin that shadows `File` and `Dir` in the including scope with VFS-backed versions using macro-generated forwarding methods.

### Provider Implementations

All in `src/vfs/providers/`:

- **`MemoryProvider`** - In-memory filesystem. Paths map to reference-counted inodes (`memory/node.cr`), which open handles (`memory/handle.cr`) share
- **`LocalProvider`** - Wraps real `::File` and `::Dir`. With a root, all operations go through `Jail` (`local/jail.cr`), which resolves paths by directory handle (`local/walk.cr`). Never pass a jailed path to `::File` or `::Dir`
- **`S3Provider`** - S3/MinIO with streaming multipart uploads and range reads
- **`ZipProvider`** - Read/write zip archives
- **`OverlayProvider`** - Union mount with copy-on-write (upper + lower layers). Read handles in the lower layer (`overlay/lower_handle.cr`) move to the upper one on copy-up
- **`EmbeddedProvider`** - Reads assets embedded into binary via `vfs-embed` CLI

### Provider Capability Detection

Providers expose capability flags (`supports_symlinks?`, `supports_hard_links?`, `supports_permissions?`, etc.) used by tests to conditionally skip unsupported operations.

### vfs-embed CLI

`src/cli/vfs_embed.cr` - Post-build tool that embeds compressed assets into compiled binaries. Built separately:

```bash
crystal build src/cli/vfs_embed.cr -o vfs-embed
./vfs-embed <binary> <assets_dir> --compression=gzip
```

## Test Organization

Specs in `spec/` mirror provider structure. Provider-specific tests are in `spec/providers/`. Tests use capability detection to skip operations not supported by specific providers.
