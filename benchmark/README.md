# VFS Benchmarks

Performance benchmarks for VFS providers.

## Files

- **`benchmark.cr`** - Main benchmarks comparing all providers
- **`generate_test_data.cr`** - Script to generate benchmark test data
- **`test_data/`** - Auto-generated test data (git-ignored)

## Running Benchmarks

From the project root:

```bash
# Run benchmarks (includes all providers: Local, Memory, Overlay, Embedded, S3)
make benchmark

# Run without Docker/S3 (includes Local, Memory, Overlay, Embedded)
crystal run --release benchmark/benchmark.cr
```

## Benchmark Design

The benchmark compares **the same operation across all providers**, making it easy to see relative performance:

```
read large (1 MB)
================================================================================
  Local    5.57k (179.62µs) (± 5.83%)  4.94MB/op   6.27× slower
 Memory   34.20k ( 29.24µs) (± 4.39%)   1.0MB/op   1.02× slower
Overlay   34.90k ( 28.65µs) (± 1.70%)   1.0MB/op        fastest
Embedded  35.10k ( 28.50µs) (± 1.50%)   1.0MB/op   1.01× faster
```

## Test Data

All providers use identical test data loaded from `test_data/`:
- **bench-small.txt** - 1 KB file
- **bench-medium.txt** - 100 KB file
- **bench-large.txt** - 1 MB file
- **bench-dir/** - Directory with 100 small files

The test data is auto-generated at compile time and stored in a git-ignored directory.

## Operations Benchmarked

### Read Operations (All Providers)
- Read large/medium/small files
- `exists?` - Check file existence
- `info` - Get file metadata
- `size` - Get file size
- `children` - List directory contents (100 files)
- `entries` - List directory entries with `.` and `..` (100 files)

### Write Operations (Writable Providers Only)
- Write large/medium/small files
- `copy` - Copy files
- `rename` - Rename files
- `mkdir` - Create directory
- `mkdir_p` - Create directory tree

Note: Read-only providers (Embedded) are automatically excluded from write benchmarks.

## Providers Benchmarked

1. **Local Provider (Baseline)** - Uses Crystal's `File`/`Dir` directly
2. **Memory Provider** - In-memory filesystem
3. **Overlay Provider** - Union filesystem (memory over memory)
4. **Embedded Provider** - Compile-time read-only filesystem
5. **S3 Provider** - Remote object storage (if configured)

## Baseline

**Local Provider is the baseline** because:
- It mirrors Crystal's native `File`/`Dir` API
- Uses filesystem operations directly (no abstraction overhead)
- Represents the theoretical best performance

Other providers show overhead compared to native filesystem operations.

## S3 Benchmarks

To run S3 benchmarks, set environment variables or use the Makefile:

```bash
# Using Makefile (automatically starts MinIO)
make benchmark

# Manual setup
export VFS_S3_TEST_BUCKET=vfs-test
export VFS_S3_ENDPOINT=http://localhost:9000
export AWS_ACCESS_KEY_ID=minioadmin
export AWS_SECRET_ACCESS_KEY=minioadmin
export AWS_REGION=us-east-1
```
