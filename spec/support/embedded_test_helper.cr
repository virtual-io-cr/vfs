require "../../src/vfs"
require "json"

# This helper is used by embedded_spec.cr to test the EmbeddedProvider
# Usage: embedded_test_helper <test_name>
# Outputs results as JSON

test_name = ARGV[0]? || ""

if test_name.empty?
  STDERR.puts "Usage: embedded_test_helper <test_name>"
  exit 1
end

begin
  vfs = VFS.embedded

  result = case test_name
           when "read_files"
             # Test reading text files
             files = {
               "/test.txt"        => vfs.file.read("/test.txt"),
               "/data/data.json"  => vfs.file.read("/data/data.json"),
               "/data/binary.dat" => vfs.file.read("/data/binary.dat"),
             }
             {success: true, files: files}
           when "read_single_file"
             # Test reading a single file (for compression tests)
             content = vfs.file.read("/test.txt")
             {success: true, content: content}
           when "list_directories"
             # Test listing directory contents
             directories = {
               "/"     => vfs.dir.children("/"),
               "/data" => vfs.dir.children("/data"),
             }
             {success: true, directories: directories}
           when "file_exists"
             # Test file existence checks
             {
               success:            true,
               test_txt_exists:    vfs.file.exists?("/test.txt"),
               nonexistent_exists: vfs.file.exists?("/nonexistent.txt"),
             }
           when "file_info"
             # Test file info
             info = vfs.file.info("/test.txt")
             {
               success:      true,
               type:         info.type.to_s,
               size:         info.size,
               is_file:      info.type.file?,
               is_directory: info.type.directory?,
             }
           when "directory_info"
             # Test directory info
             info = vfs.file.info("/data")
             {
               success:      true,
               type:         info.type.to_s,
               is_directory: info.type.directory?,
               is_file:      info.type.file?,
             }
           when "file_modes"
             # Test reading with different file modes
             read_content = vfs.file.open("/test.txt", "r", &.gets_to_end)
             {
               success:   true,
               read_mode: read_content,
             }
           when "binary_data"
             # Test binary data handling
             content = vfs.file.read("/binary.dat")
             {
               success:   true,
               size:      content.bytesize,
               has_nulls: content.includes?("\x00"),
             }
           when "path_normalization"
             # Test various path formats
             normal = vfs.file.read("/test.txt")
             double_slash = vfs.file.read("//test.txt")
             {
               success:                    true,
               normal_equals_double_slash: normal == double_slash,
             }
           when "root_directory"
             # Test root directory
             {
               success:           true,
               root_exists:       vfs.file.exists?("/"),
               root_is_directory: vfs.file.directory?("/"),
             }
           when "nested_directories"
             # Test nested directory structure
             {
               success:       true,
               data_exists:   vfs.file.directory?("/data"),
               data_children: vfs.dir.children("/data"),
             }
           when "file_not_found"
             # Test error handling for non-existent files
             begin
               vfs.file.read("/nonexistent.txt")
               {success: true, raised_error: false}
             rescue File::NotFoundError
               {success: true, raised_error: true, error_type: "NotFoundError"}
             rescue ex
               {success: true, raised_error: true, error_type: ex.class.to_s}
             end
           when "open_nonexistent"
             # Test opening non-existent file
             begin
               vfs.file.open("/nonexistent.txt", "r") { }
               {success: true, raised_error: false}
             rescue File::NotFoundError
               {success: true, raised_error: true, error_type: "NotFoundError"}
             rescue ex
               {success: true, raised_error: true, error_type: ex.class.to_s}
             end
           when "read_only_write"
             # Test that write operations fail
             begin
               vfs.file.write("/new.txt", "data")
               {success: true, write_failed: false}
             rescue VFS::ReadOnlyError
               {success: true, write_failed: true, error_type: "ReadOnlyError"}
             rescue ex
               {success: true, write_failed: true, error_type: ex.class.to_s}
             end
           when "read_only_delete"
             # Test that delete operations fail
             begin
               vfs.file.delete("/test.txt")
               {success: true, delete_failed: false}
             rescue VFS::ReadOnlyError
               {success: true, delete_failed: true, error_type: "ReadOnlyError"}
             rescue ex
               {success: true, delete_failed: true, error_type: ex.class.to_s}
             end
           when "read_only_mkdir"
             # Test that mkdir operations fail
             begin
               vfs.dir.mkdir("/newdir")
               {success: true, mkdir_failed: false}
             rescue VFS::ReadOnlyError
               {success: true, mkdir_failed: true, error_type: "ReadOnlyError"}
             rescue ex
               {success: true, mkdir_failed: true, error_type: ex.class.to_s}
             end
           when "read_only_rmdir"
             # Test that rmdir operations fail
             begin
               vfs.dir.rmdir("/data")
               {success: true, rmdir_failed: false}
             rescue VFS::ReadOnlyError
               {success: true, rmdir_failed: true, error_type: "ReadOnlyError"}
             rescue ex
               {success: true, rmdir_failed: true, error_type: ex.class.to_s}
             end
           when "read_only_rename"
             # Test that rename operations fail
             begin
               vfs.file.rename("/test.txt", "/renamed.txt")
               {success: true, rename_failed: false}
             rescue VFS::ReadOnlyError
               {success: true, rename_failed: true, error_type: "ReadOnlyError"}
             rescue ex
               {success: true, rename_failed: true, error_type: ex.class.to_s}
             end
           when "unsupported_chmod"
             # Test that chmod raises NotImplementedError
             begin
               vfs.file.chmod("/test.txt", 0o600)
               {success: true, raised_error: false}
             rescue NotImplementedError
               {success: true, raised_error: true, error_type: "NotImplementedError"}
             rescue ex
               {success: true, raised_error: true, error_type: ex.class.to_s}
             end
           when "unsupported_chown"
             # Test that chown raises NotImplementedError
             begin
               vfs.file.chown("/test.txt", 1000, 1000)
               {success: true, raised_error: false}
             rescue NotImplementedError
               {success: true, raised_error: true, error_type: "NotImplementedError"}
             rescue ex
               {success: true, raised_error: true, error_type: ex.class.to_s}
             end
           when "unsupported_symlink"
             # Test that symlinks raise NotImplementedError
             begin
               vfs.file.symlink("/test.txt", "/link.txt")
               {success: true, raised_error: false}
             rescue NotImplementedError
               {success: true, raised_error: true, error_type: "NotImplementedError"}
             rescue ex
               {success: true, raised_error: true, error_type: ex.class.to_s}
             end
           when "unsupported_link"
             # Test that hard links raise NotImplementedError
             begin
               vfs.file.link("/test.txt", "/hardlink.txt")
               {success: true, raised_error: false}
             rescue NotImplementedError
               {success: true, raised_error: true, error_type: "NotImplementedError"}
             rescue ex
               {success: true, raised_error: true, error_type: ex.class.to_s}
             end
           else
             {success: false, error: "Unknown test: #{test_name}"}
           end

  puts result.to_json
rescue ex
  error_result = {
    success:   false,
    error:     ex.message,
    backtrace: ex.backtrace,
  }
  puts error_result.to_json
  exit 1
end
