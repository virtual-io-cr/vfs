module VFS
  # Context mixin replaces File and Dir in the including scope with VFS-backed versions.
  # This allows existing code using Crystal's File and Dir to work unchanged.
  #
  # Example:
  # ```
  # class MyApp
  #   include VFS::Context
  #   with_vfs VFS.memory # Optional: configure provider (defaults to local)
  #
  #   def self.load_config
  #     File.read("config.json") # Uses VFS.memory, not ::File!
  #   end
  #
  #   def self.list_files
  #     Dir.children(".") # Uses VFS.memory, not ::Dir!
  #   end
  # end
  # ```
  #
  # Top-level usage:
  # ```
  # include VFS::Context
  # with_vfs VFS.memory
  #
  # File.write("test.txt", "data") # Uses VFS, not ::File
  # ```
  module Context
    macro included
      # Default to local filesystem to preserve normal File/Dir behavior
      @@_vfs : VFS::FileSystem?

      def self.vfs : VFS::FileSystem
        @@_vfs ||= VFS.local
      end

      def self.vfs=(fs : VFS::FileSystem)
        @@_vfs = fs
      end

      # DSL for setting VFS provider at class level
      macro with_vfs(fs)
        @@_vfs = \{{fs}}
      end

      # Define File module that shadows ::File and delegates all methods to VFS
      module File
        # Generate forwarding methods for all FileProxy methods
        \{% for method in VFS::FileProxy.methods %}
          \{% if method.visibility == :public && !method.name.starts_with?("_") && method.name != "initialize" %}
            def self.\{{method.name}}(*args, **kwargs, &)
              \{{ @type.name.gsub(/::File$/, "").id }}.vfs.file.\{{method.name}}(*args, **kwargs) do |*yield_args|
                yield *yield_args
              end
            end

            def self.\{{method.name}}(*args, **kwargs)
              \{{ @type.name.gsub(/::File$/, "").id }}.vfs.file.\{{method.name}}(*args, **kwargs)
            end
          \{% end %}
        \{% end %}
      end

      # Define Dir module that shadows ::Dir and delegates all methods to VFS
      module Dir
        # Generate forwarding methods for all DirProxy methods
        \{% for method in VFS::DirProxy.methods %}
          \{% if method.visibility == :public && !method.name.starts_with?("_") && method.name != "initialize" %}
            def self.\{{method.name}}(*args, **kwargs, &)
              \{{ @type.name.gsub(/::Dir$/, "").id }}.vfs.dir.\{{method.name}}(*args, **kwargs) do |*yield_args|
                yield *yield_args
              end
            end

            def self.\{{method.name}}(*args, **kwargs)
              \{{ @type.name.gsub(/::Dir$/, "").id }}.vfs.dir.\{{method.name}}(*args, **kwargs)
            end
          \{% end %}
        \{% end %}
      end
    end
  end
end
