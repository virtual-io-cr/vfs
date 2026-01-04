.PHONY: help build test spec benchmark benchmark-embedded benchmark-all lint format format-check check clean minio-up minio-down

# MinIO environment variables (exported for all targets)
export VFS_S3_TEST_BUCKET = vfs-test
export VFS_S3_ENDPOINT = http://localhost:9000
export AWS_ACCESS_KEY_ID = minioadmin
export AWS_SECRET_ACCESS_KEY = minioadmin
export AWS_REGION = us-east-1

# Default target
help:
	@echo "VFS Makefile"
	@echo ""
	@echo "Available targets:"
	@echo "  make build         - Build the project"
	@echo "  make test          - Run tests"
	@echo "  make benchmark     - Run benchmarks"
	@echo "  make lint          - Run linter (ameba)"
	@echo "  make format        - Format code"
	@echo "  make format-check  - Check code formatting"
	@echo "  make check         - Run all checks (format, lint, test)"
	@echo "  make clean         - Remove build artifacts"
	@echo ""
	@echo "MinIO:"
	@echo "  make minio-up      - Start MinIO container"
	@echo "  make minio-down    - Stop MinIO container"
	@echo ""
	@echo "Note: Tests and benchmarks can also be run directly:"
	@echo "  crystal spec                         (skips S3 tests)"
	@echo "  crystal run benchmark/benchmark.cr   (skips S3 benchmarks)"
	@echo ""

# Build the project
build:
	@echo "Building VFS..."
	@crystal build src/vfs.cr

# Start MinIO and wait for health check
minio-up:
	@echo "Checking MinIO status..."
	@if docker compose ps minio 2>/dev/null | grep -q "(healthy)"; then \
		echo "✓ MinIO already running"; \
	else \
		echo "Starting MinIO..."; \
		docker compose up -d --wait minio; \
		docker compose up -d minio-setup; \
		sleep 2; \
		echo "✓ MinIO is ready"; \
	fi

# Stop MinIO
minio-down:
	@echo "Stopping MinIO..."
	@docker compose down

# Run tests (with S3)
test: minio-up spec

spec: minio-up
	@echo "Running tests..."
	@crystal spec

# Generate benchmark test data
benchmark-data:
	@if [ ! -d benchmark/test_data ]; then \
		echo "Generating benchmark test data..."; \
		crystal run benchmark/generate_test_data.cr; \
	fi

# Run benchmarks (with S3)
benchmark: benchmark-data minio-up
	@echo "Running benchmarks..."
	@crystal run --release benchmark/benchmark.cr

# Run linter
lint:
	@echo "Running ameba linter..."
	@ameba

# Format code
format:
	@echo "Formatting code..."
	@crystal tool format src/ spec/ benchmark/

# Check formatting
format-check:
	@echo "Checking code formatting..."
	@crystal tool format --check src/ spec/ benchmark/

# Run all checks
check: format-check lint test
	@echo ""
	@echo "✓ All checks passed!"

# Clean build artifacts and stop MinIO
clean: minio-down
	@echo "Cleaning build artifacts..."
	@rm -f vfs
	@rm -rf .crystal
	@rm -f benchmark/*_bin
	@rm -f benchmark/*.dwarf
	@echo "✓ Clean complete!"
