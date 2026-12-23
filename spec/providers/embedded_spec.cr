require "../spec_helper"
require "json"

# ===============================================================================
# EMBEDDED PROVIDER TESTING ARCHITECTURE
# ===============================================================================
#
# The EmbeddedProvider reads from the currently executing binary via
# Process.executable_path. This creates a unique testing challenge:
#
# PROBLEM:
# - We can't test VFS.embedded directly in the spec process because our spec
#   executable doesn't have embedded assets - only the test helper does
# - The spec process itself is NOT the binary with embedded data
#
# SOLUTION:
# - Build a separate test helper executable (embedded_test_helper.cr)
# - Use VFS::Embed.embed() to inject test assets into that executable
# - Run the helper as a child process with a test name parameter
# - Helper outputs results as JSON for assertions
#
# WORKFLOW:
# 1. Spec test creates test asset files in /tmp
# 2. Spec calls run_embedded_test() with a test name
# 3. Helper function:
#    a. Compiles spec/support/embedded_test_helper.cr
#    b. Embeds assets using VFS::Embed.embed()
#    c. Executes the helper with the test name
# 4. Helper loads VFS.embedded and runs the requested test case
# 5. Helper outputs JSON results
# 6. Spec parses JSON and makes assertions
#
# TEST LOGIC LOCATION:
# - Test orchestration: This file (embedded_spec.cr)
# - Actual test logic: spec/support/embedded_test_helper.cr
# - The helper has a switch statement mapping test names to test logic
#
# WHY THIS IS NECESSARY:
# - Process.executable_path returns the currently running binary
# - When running specs, that's the spec runner, not a binary with embedded data
# - We need a separate binary where we control the embedded data
# - Child process approach allows proper isolation and testing
# ===============================================================================

# Helper to build, embed, and run the test helper
def run_embedded_test(test_name : String, assets_dir : String, binary : String, compression : VFS::Embed::Compression = VFS::Embed::Compression::Gzip)
  # Build the test helper
  output = IO::Memory.new
  error = IO::Memory.new
  args = ["build", "spec/support/embedded_test_helper.cr", "-o", binary]
  {% if flag?(:darwin) %}
    args << "--link-flags=-fuse-ld=ld"
  {% end %}
  result = Process.run(
    "crystal",
    args,
    output: output,
    error: error
  )
  unless result.success?
    raise "Failed to build test helper: #{error}"
  end

  # Embed assets using the API directly
  VFS::Embed.embed(binary, assets_dir, compression)

  # Run the embedded test helper with the specific test name
  output = IO::Memory.new
  error = IO::Memory.new
  result = Process.run(
    binary,
    [test_name],
    output: output,
    error: error
  )
  unless result.success?
    raise "Test helper failed: #{error}"
  end

  # Parse JSON output
  JSON.parse(output.to_s)
end

describe VFS::EmbeddedProvider do
  # Paths for test artifacts
  helper_binary = "/tmp/vfs_embedded_test_helper_#{Process.pid}"
  test_assets_dir = "/tmp/vfs_embedded_test_assets_#{Process.pid}"

  describe "basic file operations" do
    it "reads text files from embedded filesystem" do
      # Create test assets
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "Hello from embedded filesystem!")
      Dir.mkdir_p("#{test_assets_dir}/data")
      File.write("#{test_assets_dir}/data/data.json", %({"test": 42}))
      File.write("#{test_assets_dir}/data/binary.dat", "binary\x00data")

      begin
        results = run_embedded_test("read_files", test_assets_dir, helper_binary)

        results["success"].should be_true
        results["files"]["/test.txt"].should eq("Hello from embedded filesystem!")
        results["files"]["/data/data.json"].should eq(%({"test": 42}))
        results["files"]["/data/binary.dat"].should eq("binary\x00data")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "directory operations" do
    it "lists directory contents" do
      # Create test assets
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")
      Dir.mkdir_p("#{test_assets_dir}/data")
      File.write("#{test_assets_dir}/data/data.json", "{}")
      File.write("#{test_assets_dir}/data/binary.dat", "binary")

      begin
        results = run_embedded_test("list_directories", test_assets_dir, helper_binary)

        results["success"].should be_true
        root_entries = results["directories"]["/"].as_a.map(&.as_s)
        root_entries.should contain("test.txt")
        root_entries.should contain("data")

        data_entries = results["directories"]["/data"].as_a.map(&.as_s)
        data_entries.should contain("data.json")
        data_entries.should contain("binary.dat")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "file metadata" do
    it "checks file existence" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("file_exists", test_assets_dir, helper_binary)

        results["success"].should be_true
        results["test_txt_exists"].should be_true
        results["nonexistent_exists"].should be_false
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "returns file info" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "Hello from embedded filesystem!")

      begin
        results = run_embedded_test("file_info", test_assets_dir, helper_binary)

        results["success"].should be_true
        results["type"].should eq("File")
        results["size"].should eq(31) # "Hello from embedded filesystem!".bytesize
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "compression modes" do
    it "works with gzip compression" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "gzip test")
      binary = "#{helper_binary}_gzip"

      begin
        results = run_embedded_test("read_single_file", test_assets_dir, binary, VFS::Embed::Compression::Gzip)
        results["success"].should be_true
        results["content"].should eq("gzip test")
      ensure
        File.delete(binary) if File.exists?(binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "works with zlib compression" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "zlib test")
      binary = "#{helper_binary}_zlib"

      begin
        results = run_embedded_test("read_single_file", test_assets_dir, binary, VFS::Embed::Compression::Zlib)
        results["success"].should be_true
        results["content"].should eq("zlib test")
      ensure
        File.delete(binary) if File.exists?(binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "works with deflate compression" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "deflate test")
      binary = "#{helper_binary}_deflate"

      begin
        results = run_embedded_test("read_single_file", test_assets_dir, binary, VFS::Embed::Compression::Deflate)
        results["success"].should be_true
        results["content"].should eq("deflate test")
      ensure
        File.delete(binary) if File.exists?(binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "works with no compression" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "no compression test")
      binary = "#{helper_binary}_none"

      begin
        results = run_embedded_test("read_single_file", test_assets_dir, binary, VFS::Embed::Compression::None)
        results["success"].should be_true
        results["content"].should eq("no compression test")
      ensure
        File.delete(binary) if File.exists?(binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "file metadata" do
    it "returns correct file type for files" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        file_results = run_embedded_test("file_info", test_assets_dir, helper_binary)
        file_results["success"].should be_true
        file_results["type"].should eq("File")
        file_results["is_file"].should be_true
        file_results["is_directory"].should be_false
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "returns correct file type for directories" do
      Dir.mkdir_p(test_assets_dir)
      Dir.mkdir_p("#{test_assets_dir}/data")
      File.write("#{test_assets_dir}/data/file.txt", "content")

      begin
        dir_results = run_embedded_test("directory_info", test_assets_dir, helper_binary)
        dir_results["success"].should be_true
        dir_results["type"].should eq("Directory")
        dir_results["is_directory"].should be_true
        dir_results["is_file"].should be_false
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "file modes" do
    it "handles read mode" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "read mode content")

      begin
        results = run_embedded_test("file_modes", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["read_mode"].should eq("read mode content")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "binary data" do
    it "handles binary data correctly" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/binary.dat", "data\x00with\x00nulls")

      begin
        results = run_embedded_test("binary_data", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["size"].should eq(15)
        results["has_nulls"].should be_true
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "path handling" do
    it "normalizes paths" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("path_normalization", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["normal_equals_double_slash"].should be_true
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "handles root directory" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("root_directory", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["root_exists"].should be_true
        results["root_is_directory"].should be_true
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "handles nested directories" do
      Dir.mkdir_p(test_assets_dir)
      Dir.mkdir_p("#{test_assets_dir}/data")
      File.write("#{test_assets_dir}/data/file1.txt", "one")
      File.write("#{test_assets_dir}/data/file2.txt", "two")

      begin
        results = run_embedded_test("nested_directories", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["data_exists"].should be_true
        children = results["data_children"].as_a.map(&.as_s)
        children.should contain("file1.txt")
        children.should contain("file2.txt")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "error handling" do
    it "raises error when reading non-existent file" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("file_not_found", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["raised_error"].should be_true
        results["error_type"].should eq("NotFoundError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "raises error when opening non-existent file" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("open_nonexistent", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["raised_error"].should be_true
        results["error_type"].should eq("NotFoundError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "read-only enforcement" do
    it "raises error on write attempts" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("read_only_write", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["write_failed"].should be_true
        results["error_type"].should eq("ReadOnlyError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "raises error on delete attempts" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("read_only_delete", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["delete_failed"].should be_true
        results["error_type"].should eq("ReadOnlyError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "raises error on mkdir attempts" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("read_only_mkdir", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["mkdir_failed"].should be_true
        results["error_type"].should eq("ReadOnlyError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "raises error on rmdir attempts" do
      Dir.mkdir_p(test_assets_dir)
      Dir.mkdir_p("#{test_assets_dir}/data")
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("read_only_rmdir", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["rmdir_failed"].should be_true
        results["error_type"].should eq("ReadOnlyError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "raises error on rename attempts" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("read_only_rename", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["rename_failed"].should be_true
        results["error_type"].should eq("ReadOnlyError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end

  describe "unsupported operations" do
    it "raises error for chmod" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("unsupported_chmod", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["raised_error"].should be_true
        results["error_type"].should eq("NotImplementedError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "raises error for chown" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("unsupported_chown", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["raised_error"].should be_true
        results["error_type"].should eq("NotImplementedError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "raises error for symlinks" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("unsupported_symlink", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["raised_error"].should be_true
        results["error_type"].should eq("NotImplementedError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end

    it "raises error for hard links" do
      Dir.mkdir_p(test_assets_dir)
      File.write("#{test_assets_dir}/test.txt", "content")

      begin
        results = run_embedded_test("unsupported_link", test_assets_dir, helper_binary)
        results["success"].should be_true
        results["raised_error"].should be_true
        results["error_type"].should eq("NotImplementedError")
      ensure
        File.delete(helper_binary) if File.exists?(helper_binary)
        `rm -rf #{test_assets_dir}`
      end
    end
  end
end
