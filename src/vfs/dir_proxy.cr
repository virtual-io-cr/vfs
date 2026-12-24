module VFS
  # Drop-in replacement for Crystal's `Dir` class methods backed by a `VFS::FileSystem`.
  #
  # Accessed via `vfs.dir`. Virtual working directory changes (`#cd`) are
  # tracked per fiber on the owning `FileSystem`.
  #
  # ```
  # vfs = VFS.memory
  # vfs.dir.mkdir_p("/app/logs")
  # vfs.dir.cd("/app") do
  #   vfs.file.write("app.log", "started")
  #   vfs.dir.glob("*.log") # => ["/app/app.log"]
  # end
  # ```
  class DirProxy
    @vfs : FileSystem

    # Creates a `DirProxy` bound to `vfs`.
    def initialize(@vfs : FileSystem)
    end

    private def provider : Provider
      @vfs.provider
    end

    private def resolve(path : Path | String) : String
      @vfs.resolve_path(path)
    end

    # === DIRECTORY OPERATIONS ===

    # Opens the directory at `path` and returns a `VirtualDir` handle.
    @[Logit::Log(log_return: false)]
    def open(path : Path | String) : VirtualDir
      VirtualDir.new(resolve(path), self)
    end

    # Opens the directory at `path`, yields the `VirtualDir`, and closes it on exit.
    def open(path : Path | String, &)
      dir = open(path)
      begin
        yield dir
      ensure
        dir.close
      end
    end

    # Alias for `#open` (matches Crystal's `Dir.new`).
    def new(path : Path | String) : VirtualDir
      open(path)
    end

    # Block alias for `#open` (matches Crystal's `Dir.new`).
    def new(path : Path | String, &block)
      open(path, &block)
    end

    # Creates a single directory at `path` with permissions `mode`.
    @[Logit::Log(log_return: false)]
    def mkdir(path : Path | String, mode : Int32 | File::Permissions = 0o777) : Nil
      perms = mode.is_a?(Int32) ? File::Permissions.new(mode) : mode
      provider.mkdir(resolve(path), perms)
    end

    # Creates the directory at `path` and any missing parent directories.
    @[Logit::Log(log_return: false)]
    def mkdir_p(path : Path | String, mode : Int32 | File::Permissions = 0o777) : Nil
      perms = mode.is_a?(Int32) ? File::Permissions.new(mode) : mode
      provider.mkdir_p(resolve(path), perms)
    end

    # Removes the empty directory at `path`.
    @[Logit::Log(log_return: false)]
    def delete(path : Path | String) : Nil
      provider.rmdir(resolve(path))
    end

    # Removes the empty directory at `path`, returning `true` on success or `false` on error.
    def delete?(path : Path | String) : Bool
      delete(path)
      true
    rescue
      false
    end

    # Alias for `#delete`.
    def rmdir(path : Path | String) : Nil
      delete(path)
    end

    # Alias for `#delete?`.
    def rmdir?(path : Path | String) : Bool
      delete?(path)
    end

    # === QUERY OPERATIONS ===

    # Returns `true` if `path` exists and is a directory.
    @[Logit::Log(log_return: false)]
    def exists?(path : Path | String) : Bool
      provider.directory?(resolve(path))
    end

    # Returns `true` if the directory at `path` has no child entries.
    @[Logit::Log(log_return: false)]
    def empty?(path : Path | String) : Bool
      provider.empty?(resolve(path))
    end

    # Returns `VFS::FileInfo` metadata for the directory at `path`.
    @[Logit::Log(log_return: false)]
    def info(path : Path | String) : VFS::FileInfo
      provider.info(resolve(path))
    end

    # === LISTING OPERATIONS ===

    # Returns all entry names in `path`, including `"."` and `".."`.
    @[Logit::Log(log_return: false)]
    def entries(path : Path | String) : Array(String)
      provider.entries(resolve(path))
    end

    # Returns child entry names in `path`, excluding `"."` and `".."`.
    @[Logit::Log(log_return: false)]
    def children(path : Path | String) : Array(String)
      provider.children(resolve(path))
    end

    # Yields each entry name in `path`, including `"."` and `".."`.
    def each(path : Path | String, &block : String ->) : Nil
      entries(path).each(&block)
    end

    # Yields each child entry name in `path`, excluding `"."` and `".."`.
    def each_child(path : Path | String, &block : String ->) : Nil
      children(path).each(&block)
    end

    # === GLOB OPERATIONS ===

    # Returns sorted paths matching glob `pattern` relative to `#current` (or `/` if absolute).
    #
    # ```
    # vfs.dir.glob("/app/**/*.txt")
    # ```
    @[Logit::Log(log_return: false)]
    def glob(pattern : String, match : File::MatchOptions = File::MatchOptions.glob_default,
             follow_symlinks : Bool = false) : Array(String)
      Glob.glob(@vfs, [pattern], match: match, follow_symlinks: follow_symlinks)
    end

    # Returns sorted unique paths matching any of `patterns`.
    @[Logit::Log(log_return: false)]
    def glob(*patterns : String, match : File::MatchOptions = File::MatchOptions.glob_default,
             follow_symlinks : Bool = false) : Array(String)
      Glob.glob(@vfs, patterns.to_a, match: match, follow_symlinks: follow_symlinks)
    end

    # Yields each sorted path matching `pattern`.
    def glob(pattern : String, match : File::MatchOptions = File::MatchOptions.glob_default,
             follow_symlinks : Bool = false, &block : String ->) : Nil
      glob(pattern, match: match, follow_symlinks: follow_symlinks).each(&block)
    end

    # Yields each sorted unique path matching any of `patterns`.
    def glob(*patterns : String, match : File::MatchOptions = File::MatchOptions.glob_default,
             follow_symlinks : Bool = false, &block : String ->) : Nil
      glob(*patterns, match: match, follow_symlinks: follow_symlinks).each(&block)
    end

    # Shorthand alias for `#glob`.
    def [](pattern : String, match : File::MatchOptions = File::MatchOptions.glob_default,
           follow_symlinks : Bool = false) : Array(String)
      glob(pattern, match: match, follow_symlinks: follow_symlinks)
    end

    # Shorthand alias for `#glob` with multiple patterns.
    def [](*patterns : String, match : File::MatchOptions = File::MatchOptions.glob_default,
           follow_symlinks : Bool = false) : Array(String)
      glob(*patterns, match: match, follow_symlinks: follow_symlinks)
    end

    # === CURRENT DIRECTORY ===

    # Returns the current fiber's virtual working directory.
    def current : String
      @vfs.current_dir
    end

    # Changes the current fiber's virtual working directory to `path`.
    # Raises `File::Error` if `path` is not an existing directory.
    @[Logit::Log(log_return: false)]
    def cd(path : Path | String) : String
      new_path = @vfs.file.expand_path(path)
      # Verify it's a directory
      raise File::Error.new("Not a directory", file: new_path) unless provider.directory?(new_path)
      @vfs.current_dir = new_path
    end

    # Temporarily changes the current fiber's virtual working directory to `path`
    # for the duration of the block, restoring the previous directory on exit.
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

    # Returns the provider's temporary directory path.
    def tempdir : String
      provider.temp_directory
    end
  end
end
