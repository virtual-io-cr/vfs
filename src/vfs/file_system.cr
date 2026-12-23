require "sync/rw_lock"

module VFS
  # FileSystem is the main coordinator that holds a provider and provides
  # file and dir sub-objects for accessing File and Dir operations.
  class FileSystem
    getter provider : Provider
    getter! file : FileProxy
    getter! dir : DirProxy

    @default_dir : String
    @fiber_dirs : Hash(UInt64, String)
    @dir_lock : Sync::RWLock

    def initialize(@provider : Provider, cwd : String? = nil)
      # Default CWD to "/" or caller can specify
      @default_dir = cwd || "/"
      @fiber_dirs = {} of UInt64 => String
      @dir_lock = Sync::RWLock.new
      @file = FileProxy.new(self)
      @dir = DirProxy.new(self)
    end

    # Fiber-local virtual CWD
    def current_dir : String
      @dir_lock.read { @fiber_dirs[Fiber.current.object_id]? || @default_dir }
    end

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

    # Resolve relative paths against fiber-local virtual CWD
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
