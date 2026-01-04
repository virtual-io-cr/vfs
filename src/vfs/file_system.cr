module VFS
  # FileSystem is the main coordinator that holds a provider and provides
  # file and dir sub-objects for accessing File and Dir operations.
  class FileSystem
    getter provider : Provider
    getter! file : FileProxy
    getter! dir : DirProxy

    @current_dir : String # Virtual CWD (managed here, not by provider)

    def initialize(@provider : Provider, cwd : String? = nil)
      # Default CWD to "/" or caller can specify
      @current_dir = cwd || "/"
      @file = FileProxy.new(self)
      @dir = DirProxy.new(self)
    end

    property current_dir : String

    # Resolve relative paths against virtual CWD
    @[Logit::Log(log_args: false, log_return: false)]
    def resolve_path(path : Path | String) : String
      p = Path.new(path)
      if p.absolute?
        p.to_s
      else
        Path.new(@current_dir, path).normalize.to_s
      end
    end
  end
end
