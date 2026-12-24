require "sync/rw_lock"

module VFS
  # Main coordinator that pairs a `Provider` with fiber-local virtual working
  # directory state and exposes `FileProxy` (`#file`) and `DirProxy` (`#dir`).
  #
  # ```
  # vfs = VFS::FileSystem.new(VFS::MemoryProvider.new)
  # vfs.file.write("/hello.txt", "world")
  # vfs.dir.children("/") # => ["hello.txt"]
  # ```
  class FileSystem
    # Underlying storage provider.
    getter provider : Provider

    # Drop-in `File`-compatible proxy bound to this filesystem.
    getter! file : FileProxy

    # Drop-in `Dir`-compatible proxy bound to this filesystem.
    getter! dir : DirProxy

    @default_dir : String
    @fiber_dirs : Hash(UInt64, String)
    @dir_lock : Sync::RWLock

    # Creates a new `FileSystem` wrapping `provider`, optionally starting at
    # virtual working directory `cwd` (defaults to `"/"`).
    def initialize(@provider : Provider, cwd : String? = nil)
      # Default CWD to "/" or caller can specify
      @default_dir = cwd || "/"
      @fiber_dirs = {} of UInt64 => String
      @dir_lock = Sync::RWLock.new
      @file = FileProxy.new(self)
      @dir = DirProxy.new(self)
    end

    # Returns the current fiber's virtual working directory.
    def current_dir : String
      @dir_lock.read { @fiber_dirs[Fiber.current.object_id]? || @default_dir }
    end

    # Sets the current fiber's virtual working directory.
    # Raises `ArgumentError` if `dir` contains a null byte.
    def current_dir=(dir : String) : String
      raise ArgumentError.new("Path contains null byte") if dir.includes?('\0')
      fid = Fiber.current.object_id
      @dir_lock.write do
        if dir == @default_dir
          @fiber_dirs.delete(fid)
        else
          @fiber_dirs[fid] = dir
        end
      end
      dir
    end

    # Resolves `path` against `#current_dir` if relative, returning an absolute
    # path string. Raises `ArgumentError` if `path` contains a null byte.
    @[Logit::Log(log_args: false, log_return: false)]
    def resolve_path(path : Path | String) : String
      str = path.to_s
      raise ArgumentError.new("Path contains null byte") if str.includes?('\0')

      p = Path.new(str)
      if p.absolute?
        p.to_s
      else
        Path.new(current_dir, str).normalize.to_s
      end
    end
  end
end
