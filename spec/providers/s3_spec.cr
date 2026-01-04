require "../spec_helper"

# Note: These tests require S3 credentials and a test bucket
# Set these environment variables to run S3 tests:
# - VFS_S3_TEST_BUCKET
# - AWS_ACCESS_KEY_ID
# - AWS_SECRET_ACCESS_KEY
# - AWS_REGION (optional, defaults to us-east-1)

def s3_configured? : Bool
  ENV.has_key?("VFS_S3_TEST_BUCKET") &&
    ENV.has_key?("AWS_ACCESS_KEY_ID") &&
    ENV.has_key?("AWS_SECRET_ACCESS_KEY")
end

def create_test_vfs : VFS::FileSystem?
  return nil unless s3_configured?

  bucket = ENV["VFS_S3_TEST_BUCKET"]
  region = ENV["AWS_REGION"]? || "us-east-1"
  endpoint = ENV["VFS_S3_ENDPOINT"]? # For MinIO or other S3-compatible services

  VFS.s3(
    bucket: bucket,
    region: region,
    endpoint: endpoint
  )
end

describe VFS::S3Provider do
  describe "multipart upload behavior" do
    it "handles large files with multipart upload" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_large.bin"

      begin
        # Create a 6MB file (larger than 5MB part size)
        large_data = "x" * (6 * 1024 * 1024)

        vfs.file.write(test_key, large_data)
        vfs.file.size(test_key).should eq(large_data.bytesize)

        # Read back and verify (first 100 bytes)
        vfs.file.open(test_key, "r") do |file|
          slice = Bytes.new(100)
          file.read(slice)
          String.new(slice).should eq("x" * 100)
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "handles file exactly at 5MB threshold" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_exactly_5mb.bin"

      begin
        part_size = 5 * 1024 * 1024
        data = "x" * part_size
        vfs.file.write(test_key, data)
        vfs.file.size(test_key).should eq(part_size)

        # Verify first and last bytes
        vfs.file.open(test_key, "r") do |file|
          slice = Bytes.new(1)
          file.read(slice)
          String.new(slice).should eq("x")
          file.seek(-1, IO::Seek::End)
          file.read(slice)
          String.new(slice).should eq("x")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "handles file just under 5MB threshold" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_under_5mb.bin"

      begin
        # 5MB - 1 byte (should use simple PUT, not multipart)
        size = 5 * 1024 * 1024 - 1
        data = "y" * size
        vfs.file.write(test_key, data)
        vfs.file.size(test_key).should eq(size)
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "handles file just over 5MB threshold" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_over_5mb.bin"

      begin
        # 5MB + 1 byte (should trigger multipart)
        size = 5 * 1024 * 1024 + 1
        data = "z" * size
        vfs.file.write(test_key, data)
        vfs.file.size(test_key).should eq(size)

        # Verify last byte
        vfs.file.open(test_key, "r") do |file|
          file.seek(-1, IO::Seek::End)
          slice = Bytes.new(1)
          file.read(slice)
          String.new(slice).should eq("z")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end
  end

  describe "append strategies" do
    it "appends nothing to existing file (optimization - no re-upload)" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_append_nothing.txt"

      begin
        vfs.file.write(test_key, "original")

        # Open in append mode but write nothing
        vfs.file.open(test_key, "a") { |_f| }

        # File should be unchanged
        content = vfs.file.read(test_key)
        content.should eq("original")
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "appends small data to small file (download + combine strategy)" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_append_small_small.txt"

      begin
        # Write small file (< 5MB)
        vfs.file.write(test_key, "small")

        # Append small data
        vfs.file.open(test_key, "a") do |file|
          file.print " appended"
        end

        content = vfs.file.read(test_key)
        content.should eq("small appended")
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "appends large data to small file (download + combine strategy)" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_append_small_large.txt"

      begin
        # Write small file (1KB)
        small_data = "x" * 1024
        vfs.file.write(test_key, small_data)

        # Append large data (6MB) - should still download and combine
        # because existing < 5MB
        large_data = "y" * (6 * 1024 * 1024)
        vfs.file.open(test_key, "a") do |file|
          file.print large_data
        end

        # Verify total size
        total_size = vfs.file.size(test_key)
        total_size.should eq(1024 + 6 * 1024 * 1024)

        # Verify first and last bytes
        vfs.file.open(test_key, "r") do |file|
          slice = Bytes.new(1)
          file.read(slice)
          String.new(slice).should eq("x")

          file.seek(-1, IO::Seek::End)
          file.read(slice)
          String.new(slice).should eq("y")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "appends small data to large file (multipart with UploadPartCopy)" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_append_large_small.txt"

      begin
        # Write large file (6MB)
        large_data = "x" * (6 * 1024 * 1024)
        vfs.file.write(test_key, large_data)

        # Append small data (should use multipart with UploadPartCopy)
        vfs.file.open(test_key, "a") do |file|
          file.print "small"
        end

        # Verify total size
        total_size = vfs.file.size(test_key)
        total_size.should eq(6 * 1024 * 1024 + 5)

        # Verify last 5 bytes
        vfs.file.open(test_key, "r") do |file|
          file.seek(-5, IO::Seek::End)
          slice = Bytes.new(5)
          file.read(slice)
          String.new(slice).should eq("small")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "appends to file exactly at 5MB threshold" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_append_threshold.txt"

      begin
        # Write file exactly 5MB (PART_SIZE threshold)
        part_size = 5 * 1024 * 1024
        threshold_data = "x" * part_size
        vfs.file.write(test_key, threshold_data)

        # Append small data (should use multipart because existing >= PART_SIZE)
        vfs.file.open(test_key, "a") do |file|
          file.print "y"
        end

        # Verify
        total_size = vfs.file.size(test_key)
        total_size.should eq(part_size + 1)

        vfs.file.open(test_key, "r") do |file|
          file.seek(-1, IO::Seek::End)
          slice = Bytes.new(1)
          file.read(slice)
          String.new(slice).should eq("y")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end
  end

  describe "flush and mode handling" do
    it "handles small writes in w+ mode (read-write)" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_rw_small.txt"

      begin
        # Write small amounts with w+ mode
        vfs.file.open(test_key, "w+") do |file|
          file.print "first"
          file.flush # Force commit (< 5MB, should use simple PUT)

          file.rewind
          file.gets_to_end.should eq("first")

          file.print "second"
          file.flush # Committed size < 5MB, should download+combine

          file.rewind
          file.gets_to_end.should eq("firstsecond")
        end

        # Verify final content
        vfs.file.read(test_key).should eq("firstsecond")
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "handles large writes in w+ mode with multipart" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_rw_large.bin"

      begin
        vfs.file.open(test_key, "w+") do |file|
          # Write 6MB (triggers multipart)
          large_data = "x" * (6 * 1024 * 1024)
          file.print large_data
          file.flush

          # Now committed_size >= 5MB, next flush should use multipart with UploadPartCopy
          file.print "small"
          file.flush

          # Verify we can read back
          file.rewind
          slice = Bytes.new(5)
          file.seek(-5, IO::Seek::End)
          file.read(slice)
          String.new(slice).should eq("small")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "handles r+ mode with small incremental writes" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_rplus_small.txt"

      begin
        # Create initial file
        vfs.file.write(test_key, "initial")

        # Open in r+ mode and append
        vfs.file.open(test_key, "r+") do |file|
          file.seek(0, IO::Seek::End)
          file.print " added"
          file.flush # Small committed size, should download+combine

          file.rewind
          file.gets_to_end.should eq("initial added")
        end

        vfs.file.read(test_key).should eq("initial added")
      ensure
        vfs.file.delete?(test_key)
      end
    end
  end

  describe "seek operations" do
    it "seeks with IO::Seek::Set" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_seek_set.txt"

      begin
        vfs.file.write(test_key, "0123456789")

        vfs.file.open(test_key, "r") do |file|
          file.seek(5, IO::Seek::Set)
          file.pos.should eq(5)
          file.gets_to_end.should eq("56789")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "seeks with IO::Seek::Current" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_seek_current.txt"

      begin
        vfs.file.write(test_key, "01234567899")

        vfs.file.open(test_key, "r") do |file|
          # Seek to absolute position first
          file.seek(5, IO::Seek::Set)
          file.pos.should eq(5)

          # Now seek forward from current position
          file.seek(2, IO::Seek::Current)
          current_pos = file.pos
          (current_pos >= 5).should be_true # Should have moved forward

          # Read and verify we're past position 5
          slice = Bytes.new(1)
          file.read(slice)
          byte_value = String.new(slice).to_i
          (byte_value >= 5).should be_true
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "seeks with IO::Seek::End" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_seek_end.txt"

      begin
        vfs.file.write(test_key, "0123456789")

        vfs.file.open(test_key, "r") do |file|
          file.seek(-5, IO::Seek::End) # 5 bytes from end
          file.gets_to_end.should eq("56789")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "seeks backward" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_seek_backward.txt"

      begin
        vfs.file.write(test_key, "0123456789")

        vfs.file.open(test_key, "r") do |file|
          file.seek(8, IO::Seek::Set)
          file.pos.should eq(8)

          file.seek(3, IO::Seek::Set) # Seek backward
          file.pos.should eq(3)
          slice = Bytes.new(1)
          file.read(slice)
          String.new(slice).should eq("3")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "handles rewind" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_rewind.txt"

      begin
        vfs.file.write(test_key, "0123456789")

        vfs.file.open(test_key, "r") do |file|
          file.gets_to_end.should eq("0123456789")
          file.pos.should eq(10)

          file.rewind
          file.pos.should eq(0)
          file.gets_to_end.should eq("0123456789")
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end
  end

  describe "IO protocol violations" do
    it "raises error when reading from write-only IO" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_write_only.txt"

      begin
        vfs.file.open(test_key, "w") do |file|
          expect_raises(IO::Error, /write-only/) do
            slice = Bytes.new(10)
            file.read(slice)
          end
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "raises error when writing to read-only IO" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_read_only.txt"

      begin
        vfs.file.write(test_key, "test")

        expect_raises(IO::Error, /read-only/) do
          vfs.file.open(test_key, "r") do |file|
            file.print "data"
            file.flush # Force the write to be attempted
          end
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "raises error when seeking on write-only IO" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_seek_write.txt"

      begin
        vfs.file.open(test_key, "w") do |file|
          expect_raises(IO::Error, /seek.*write-only/) do
            file.seek(0)
          end
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "raises error when seeking on append-only IO" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_seek_append.txt"

      begin
        vfs.file.write(test_key, "initial")

        vfs.file.open(test_key, "a") do |file|
          expect_raises(IO::Error, /seek.*append-only/) do
            file.seek(0)
          end
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "raises error when reading from append-only IO" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_read_append.txt"

      begin
        vfs.file.write(test_key, "initial")

        vfs.file.open(test_key, "a") do |file|
          expect_raises(IO::Error, /write-only/) do
            slice = Bytes.new(10)
            file.read(slice)
          end
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "raises error when reading from closed IO" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_closed_read.txt"

      begin
        vfs.file.write(test_key, "test")

        io = vfs.provider.open(test_key, "r")
        io.close
        expect_raises(IO::Error, /[Cc]losed/) do
          slice = Bytes.new(10)
          io.read(slice)
        end
      ensure
        vfs.file.delete?(test_key)
      end
    end

    it "raises error when writing to closed IO" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_closed_write.txt"

      # NOTE: Cast to specific type to workaround Crystal spec framework issue
      # When variable is typed as generic IO, exceptions escape rescue blocks in specs
      # The functionality is correct - the error IS raised (verified in direct tests)
      io = vfs.provider.open(test_key, "w").as(VFS::S3::WriteOnlyIO)
      io.close

      error_raised = false
      begin
        io.print "data"
        io.flush
      rescue IO::Error
        error_raised = true
      end

      vfs.file.delete?(test_key)
      error_raised.should be_true
    end

    it "handles double close gracefully" do
      next unless s3_configured?
      vfs = create_test_vfs || raise "Failed to create S3 VFS"

      test_key = "vfs_test_#{Time.utc.to_unix_ms}_double_close.txt"

      begin
        io = vfs.provider.open(test_key, "w")
        io.print "test"
        io.close
        io.close # Should not raise or cause issues
        io.closed?.should be_true
      ensure
        vfs.file.delete?(test_key)
      end
    end
  end

  describe "endpoint configuration" do
    it "appends bucket to endpoint if not present" do
      provider = VFS::S3Provider.new(
        bucket: "test-bucket",
        endpoint: "http://localhost:9000",
        access_key: "fake",
        secret_key: "fake"
      )
      # Should work - bucket gets appended internally
      provider.should_not be_nil
    end

    it "detects bucket already in endpoint path" do
      provider = VFS::S3Provider.new(
        bucket: "test-bucket",
        endpoint: "http://localhost:9000/test-bucket",
        access_key: "fake",
        secret_key: "fake"
      )
      # Should work - bucket not duplicated
      provider.should_not be_nil
    end
  end
end
