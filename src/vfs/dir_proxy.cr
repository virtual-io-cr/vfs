module VFS
  # DirProxy provides all Dir static methods using a VFS provider.
  # Accessed via `vfs.dir`.
  class DirProxy
    @vfs : FileSystem

    def initialize(@vfs : FileSystem)
    end

    private def provider : Provider
      @vfs.provider
    end

    private def resolve(path : Path | String) : String
      @vfs.resolve_path(path)
    end

    # === DIRECTORY OPERATIONS ===

    @[Logit::Log(log_return: false)]
    def open(path : Path | String) : VirtualDir
      VirtualDir.new(resolve(path), self)
    end

    def open(path : Path | String, &)
      dir = open(path)
      begin
        yield dir
      ensure
        dir.close
      end
    end

    # Alias for open (matches Crystal's Dir.new)
    def new(path : Path | String) : VirtualDir
      open(path)
    end

    def new(path : Path | String, &block)
      open(path, &block)
    end

    @[Logit::Log(log_return: false)]
    def mkdir(path : Path | String, mode : Int32 | File::Permissions = 0o777) : Nil
      perms = mode.is_a?(Int32) ? File::Permissions.new(mode) : mode
      provider.mkdir(resolve(path), perms)
    end

    @[Logit::Log(log_return: false)]
    def mkdir_p(path : Path | String, mode : Int32 | File::Permissions = 0o777) : Nil
      perms = mode.is_a?(Int32) ? File::Permissions.new(mode) : mode
      provider.mkdir_p(resolve(path), perms)
    end

    @[Logit::Log(log_return: false)]
    def delete(path : Path | String) : Nil
      provider.rmdir(resolve(path))
    end

    def delete?(path : Path | String) : Bool
      delete(path)
      true
    rescue
      false
    end

    def rmdir(path : Path | String) : Nil
      delete(path)
    end

    def rmdir?(path : Path | String) : Bool
      delete?(path)
    end

    # === QUERY OPERATIONS ===

    @[Logit::Log(log_return: false)]
    def exists?(path : Path | String) : Bool
      provider.directory?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def empty?(path : Path | String) : Bool
      provider.empty?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def info(path : Path | String) : VFS::FileInfo
      provider.info(resolve(path))
    end

    # === LISTING OPERATIONS ===

    @[Logit::Log(log_return: false)]
    def entries(path : Path | String) : Array(String)
      provider.entries(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def children(path : Path | String) : Array(String)
      provider.children(resolve(path))
    end

    def each(path : Path | String, &block : String ->) : Nil
      entries(path).each(&block)
    end

    def each_child(path : Path | String, &block : String ->) : Nil
      children(path).each(&block)
    end

    # === GLOB OPERATIONS ===

    @[Logit::Log(log_return: false)]
    def glob(pattern : String, match : File::MatchOptions = File::MatchOptions.glob_default,
             follow_symlinks : Bool = false) : Array(String)
      Glob.glob(@vfs, [pattern], match: match, follow_symlinks: follow_symlinks)
    end

    @[Logit::Log(log_return: false)]
    def glob(*patterns : String, match : File::MatchOptions = File::MatchOptions.glob_default,
             follow_symlinks : Bool = false) : Array(String)
      Glob.glob(@vfs, patterns.to_a, match: match, follow_symlinks: follow_symlinks)
    end

    def glob(pattern : String, match : File::MatchOptions = File::MatchOptions.glob_default,
             follow_symlinks : Bool = false, &block : String ->) : Nil
      glob(pattern, match: match, follow_symlinks: follow_symlinks).each(&block)
    end

    def glob(*patterns : String, match : File::MatchOptions = File::MatchOptions.glob_default,
             follow_symlinks : Bool = false, &block : String ->) : Nil
      glob(*patterns, match: match, follow_symlinks: follow_symlinks).each(&block)
    end

    def [](pattern : String, match : File::MatchOptions = File::MatchOptions.glob_default,
           follow_symlinks : Bool = false) : Array(String)
      glob(pattern, match: match, follow_symlinks: follow_symlinks)
    end

    def [](*patterns : String, match : File::MatchOptions = File::MatchOptions.glob_default,
           follow_symlinks : Bool = false) : Array(String)
      glob(*patterns, match: match, follow_symlinks: follow_symlinks)
    end

    # === CURRENT DIRECTORY ===

    def current : String
      @vfs.current_dir
    end

    @[Logit::Log(log_return: false)]
    def cd(path : Path | String) : String
      new_path = @vfs.file.expand_path(path)
      # Verify it's a directory
      raise File::Error.new("Not a directory", file: new_path) unless provider.directory?(new_path)
      @vfs.current_dir = new_path
    end

    def cd(path : Path | String, &)
      old_dir = @vfs.current_dir
      begin
        cd(path)
        yield
      ensure
        @vfs.current_dir = old_dir
      end
    end

    # === TEMPORARY DIRECTORY ===

    def tempdir : String
      provider.temp_directory
    end
  end
end
