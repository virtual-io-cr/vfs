#!/usr/bin/env crystal

# Script to generate benchmark test data
# This creates consistent test files that all providers can use

require "file_utils"

DATA_DIR = "#{__DIR__}/test_data"

# Ensure directory exists
Dir.mkdir_p(DATA_DIR)
Dir.mkdir_p("#{DATA_DIR}/bench-dir")

# Generate test files with specific sizes
File.write("#{DATA_DIR}/bench-small.txt", "x" * 1024)          # 1 KB
File.write("#{DATA_DIR}/bench-medium.txt", "x" * (100 * 1024)) # 100 KB
File.write("#{DATA_DIR}/bench-large.txt", "x" * (1024 * 1024)) # 1 MB

# Generate 100 files in bench-dir for directory operations
100.times do |i|
  File.write("#{DATA_DIR}/bench-dir/file#{i}.txt", "content#{i}")
end

puts "✓ Test data generated in #{DATA_DIR}"
puts "  - bench-small.txt (1 KB)"
puts "  - bench-medium.txt (100 KB)"
puts "  - bench-large.txt (1 MB)"
puts "  - bench-dir/ (100 files)"
