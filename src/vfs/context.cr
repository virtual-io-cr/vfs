require "sync/rw_lock"

module VFS
  # Context mixin that replaces `File` and `Dir` in the including scope with
  # VFS-backed versions, allowing existing code using Crystal's `File` and `Dir`
  # to work unchanged.
  #
  # ```
  # class MyApp
  #   include VFS::Context
  #   with_vfs VFS.memory # Optional: configure class-level provider (defaults to VFS.local)
  #
  #   def self.load_config
  #     File.read("/config.json") # Uses VFS.memory, not ::File!
  #   end
  #
  #   def self.list_files
  #     Dir.children("/") # Uses VFS.memory, not ::Dir!
  #   end
  # end
  # ```
  #
  # Fiber-local overrides isolate concurrent fibers without mutating shared
  # class state:
  #
  # ```
  # VFS::Context.with_vfs(VFS.memory) do
  #   MyApp.vfs.file.write("/config.json", "{}")
  #   MyApp.load_config # => "{}"
  # end
  # ```
  module Context
    @@_fiber_vfs_lock = Sync::RWLock.new
    @@_fiber_vfs = {} of UInt64 => VFS::FileSystem

    # Returns the fiber-local `VFS::FileSystem` override if active, or `nil`.
    def self.current_vfs? : VFS::FileSystem?
      @@_fiber_vfs_lock.read { @@_fiber_vfs[Fiber.current.object_id]? }
    end

    # Sets `fs` as the fiber-local VFS override for the duration of the block,
    # restoring the previous override (if any) when the block exits.
    #
    # ```
    # VFS::Context.with_vfs(VFS.memory) do
    #   # All VFS::Context-enabled classes in this fiber see this memory FS
    # end
    # ```
    def self.with_vfs(fs : VFS::FileSystem, &)
      fid = Fiber.current.object_id
      previous = @@_fiber_vfs_lock.write do
        prev = @@_fiber_vfs[fid]?
        @@_fiber_vfs[fid] = fs
        prev
      end
      begin
        yield
      ensure
        @@_fiber_vfs_lock.write do
          if previous
            @@_fiber_vfs[fid] = previous
          else
            @@_fiber_vfs.delete(fid)
          end
        end
      end
    end

    macro included
      # Default to local filesystem to preserve normal File/Dir behavior
      @@_vfs : VFS::FileSystem?

      def self.vfs : VFS::FileSystem
        VFS::Context.current_vfs? || (@@_vfs ||= VFS.local)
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
