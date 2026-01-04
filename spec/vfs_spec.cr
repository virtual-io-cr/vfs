require "./spec_helper"

describe VFS do
  describe "factory methods" do
    it "creates memory filesystem" do
      vfs = VFS.memory
      vfs.should be_a(VFS::FileSystem)
      vfs.provider.should be_a(VFS::MemoryProvider)
    end

    it "creates local filesystem" do
      vfs = VFS.local
      vfs.should be_a(VFS::FileSystem)
      vfs.provider.should be_a(VFS::LocalProvider)
    end

    it "provides default filesystem" do
      vfs = VFS.default
      vfs.should be_a(VFS::FileSystem)
      # Default should be memory for safety
      vfs.provider.should be_a(VFS::MemoryProvider)
    end

    it "creates independent instances" do
      vfs1 = VFS.memory
      vfs2 = VFS.memory

      vfs1.file.write("/test.txt", "vfs1")
      vfs2.file.write("/test.txt", "vfs2")

      vfs1.file.read("/test.txt").should eq("vfs1")
      vfs2.file.read("/test.txt").should eq("vfs2")
    end
  end

  describe "integration - file and directory operations" do
    it "creates directory structure and files" do
      vfs = VFS.memory

      vfs.dir.mkdir_p("/app/config")
      vfs.dir.mkdir_p("/app/data")
      vfs.dir.mkdir_p("/app/logs")

      vfs.file.write("/app/config/settings.json", "{}")
      vfs.file.write("/app/data/cache.db", "")

      vfs.file.exists?("/app/config/settings.json").should be_true
      vfs.file.exists?("/app/data/cache.db").should be_true

      children = vfs.dir.children("/app")
      children.should contain("config")
      children.should contain("data")
      children.should contain("logs")
    end

    it "copies files within filesystem" do
      vfs = VFS.memory

      vfs.file.write("/source.txt", "original content")
      vfs.file.copy("/source.txt", "/backup.txt")

      vfs.file.read("/source.txt").should eq("original content")
      vfs.file.read("/backup.txt").should eq("original content")
    end

    it "renames and moves files" do
      vfs = VFS.memory

      vfs.dir.mkdir("/old_dir")
      vfs.dir.mkdir("/new_dir")
      vfs.file.write("/old_dir/file.txt", "data")

      vfs.file.rename("/old_dir/file.txt", "/new_dir/file.txt")

      vfs.file.exists?("/old_dir/file.txt").should be_false
      vfs.file.exists?("/new_dir/file.txt").should be_true
    end

    it "globs across directory structure" do
      vfs = VFS.memory

      vfs.dir.mkdir_p("/src/components")
      vfs.dir.mkdir_p("/src/utils")
      vfs.file.write("/src/main.cr", "")
      vfs.file.write("/src/components/button.cr", "")
      vfs.file.write("/src/components/input.cr", "")
      vfs.file.write("/src/utils/helpers.cr", "")
      vfs.file.write("/README.md", "")

      cr_files = vfs.dir.glob("/**/*.cr")
      cr_files.should contain("/src/main.cr")
      cr_files.should contain("/src/components/button.cr")
      cr_files.should contain("/src/components/input.cr")
      cr_files.should contain("/src/utils/helpers.cr")
      cr_files.should_not contain("/README.md")
    end

    it "manages virtual cwd correctly" do
      vfs = VFS.memory

      vfs.dir.current.should eq("/")

      vfs.dir.mkdir("/project")
      vfs.dir.cd("/project")
      vfs.dir.current.should eq("/project")

      # Relative operations work from current dir
      vfs.file.write("local.txt", "content")
      vfs.file.exists?("/project/local.txt").should be_true

      # Absolute paths still work
      vfs.file.write("/root.txt", "root")
      vfs.file.exists?("/root.txt").should be_true
    end

    it "supports complex file operations workflow" do
      vfs = VFS.memory

      # Create project structure
      vfs.dir.mkdir_p("/project/src")
      vfs.dir.mkdir_p("/project/spec")

      # Write source files
      vfs.file.write("/project/src/app.cr", "# Application code")
      vfs.file.write("/project/spec/app_spec.cr", "# Tests")

      # Read and modify
      content = vfs.file.read("/project/src/app.cr")
      modified = content + "\n# Added line"
      vfs.file.write("/project/src/app.cr", modified)

      # Verify
      new_content = vfs.file.read("/project/src/app.cr")
      new_content.should contain("Added line")

      # List all Crystal files
      cr_files = vfs.dir.glob("/project/**/*.cr")
      cr_files.size.should eq(2)
    end
  end

  describe "integration - with block forms" do
    it "uses file and directory handles with blocks" do
      vfs = VFS.memory

      vfs.file.open("/data.txt", "w") do |file|
        file.puts "line 1"
        file.puts "line 2"
        file.puts "line 3"
      end

      lines = [] of String
      vfs.file.open("/data.txt", "r") do |file|
        file.each_line { |line| lines << line }
      end

      lines.should eq(["line 1", "line 2", "line 3"])
    end

    it "changes directory temporarily with block" do
      vfs = VFS.memory

      vfs.dir.mkdir("/temp")
      vfs.dir.mkdir("/work")

      original = vfs.dir.current
      vfs.dir.cd("/temp") do
        vfs.dir.current.should eq("/temp")
        vfs.file.write("temp_file.txt", "temp")
      end

      vfs.dir.current.should eq(original)
      vfs.file.exists?("/temp/temp_file.txt").should be_true
    end
  end

  describe "integration - error handling" do
    it "raises error for missing file" do
      vfs = VFS.memory
      expect_raises(File::NotFoundError) do
        vfs.file.read("/nonexistent.txt")
      end
    end

    it "raises error for missing directory" do
      vfs = VFS.memory
      expect_raises(File::NotFoundError) do
        vfs.dir.entries("/nonexistent_dir")
      end
    end

    it "raises error when deleting non-empty directory" do
      vfs = VFS.memory
      vfs.dir.mkdir("/nonempty")
      vfs.file.write("/nonempty/file.txt", "")

      expect_raises(File::Error) do
        vfs.dir.delete("/nonempty")
      end
    end

    it "uses safe delete? methods" do
      vfs = VFS.memory
      vfs.file.write("/exists.txt", "")

      vfs.file.delete?("/exists.txt").should be_true
      vfs.file.delete?("/missing.txt").should be_false

      vfs.dir.mkdir("/exists_dir")
      vfs.dir.delete?("/exists_dir").should be_true
      vfs.dir.delete?("/missing_dir").should be_false
    end
  end

  describe "integration - metadata operations" do
    it "manages file permissions" do
      vfs = VFS.memory
      vfs.file.write("/perms.txt", "")

      vfs.file.chmod("/perms.txt", 0o644)
      info = vfs.file.info("/perms.txt")
      info.permissions.should eq(File::Permissions.new(0o644))

      vfs.file.chmod("/perms.txt", 0o755)
      info = vfs.file.info("/perms.txt")
      info.permissions.should eq(File::Permissions.new(0o755))
    end

    it "manages file timestamps" do
      vfs = VFS.memory
      vfs.file.write("/timed.txt", "")

      time1 = Time.utc(2020, 1, 1)
      time2 = Time.utc(2021, 1, 1)

      vfs.file.utime(time1, time2, "/timed.txt")
      info = vfs.file.info("/timed.txt")
      info.modification_time.should eq(time2)
    end

    it "provides file info" do
      vfs = VFS.memory
      vfs.file.write("/info.txt", "test content")

      info = vfs.file.info("/info.txt")
      info.type.file?.should be_true
      info.size.should eq(12) # "test content" is 12 bytes
    end

    it "distinguishes files from directories" do
      vfs = VFS.memory
      vfs.file.write("/file.txt", "")
      vfs.dir.mkdir("/directory")

      vfs.file.file?("/file.txt").should be_true
      vfs.file.file?("/directory").should be_false

      vfs.file.directory?("/file.txt").should be_false
      vfs.file.directory?("/directory").should be_true
    end
  end

  describe "integration - real-world scenarios" do
    it "simulates application configuration management" do
      vfs = VFS.memory

      # Setup config directory
      vfs.dir.mkdir_p("/etc/app")

      # Write default config
      default_config = {
        "database" => "sqlite",
        "port"     => 3000,
      }.to_json
      vfs.file.write("/etc/app/config.json", default_config)

      # Read and parse config
      content = vfs.file.read("/etc/app/config.json")
      content.should contain("sqlite")
      content.should contain("3000")

      # Update config
      vfs.file.write("/etc/app/config.json", content.gsub("3000", "8080"))

      # Verify update
      updated = vfs.file.read("/etc/app/config.json")
      updated.should contain("8080")
      updated.should_not contain("3000")
    end

    it "simulates log file rotation" do
      vfs = VFS.memory

      vfs.dir.mkdir("/var/log")

      # Create current log
      vfs.file.write("/var/log/app.log", "old logs\n")

      # Rotate
      vfs.file.rename("/var/log/app.log", "/var/log/app.log.1")

      # Create new log
      vfs.file.write("/var/log/app.log", "new logs\n")

      # Verify
      vfs.file.read("/var/log/app.log").should eq("new logs\n")
      vfs.file.read("/var/log/app.log.1").should eq("old logs\n")
    end

    it "simulates file backup system" do
      vfs = VFS.memory

      vfs.dir.mkdir_p("/data")
      vfs.dir.mkdir_p("/backups")

      # Create data files
      vfs.file.write("/data/file1.txt", "important 1")
      vfs.file.write("/data/file2.txt", "important 2")

      # Backup all files
      vfs.dir.glob("/data/*.txt").each do |source|
        basename = vfs.file.basename(source)
        backup = "/backups/#{basename}.bak"
        vfs.file.copy(source, backup)
      end

      # Verify backups
      vfs.file.exists?("/backups/file1.txt.bak").should be_true
      vfs.file.exists?("/backups/file2.txt.bak").should be_true
      vfs.file.read("/backups/file1.txt.bak").should eq("important 1")
    end
  end

  describe "version" do
    it "has version constant" do
      VFS::VERSION.should be_a(String)
      VFS::VERSION.should_not be_empty
    end
  end
end
