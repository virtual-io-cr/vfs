require "../../open_mode"
require "./local_file"
require "./walk"

module VFS
  # :nodoc:
  # File operations confined to the tree below a root directory.
  #
  # Every path is walked with `JailWalk` and the operation itself is carried out
  # by an `*at` system call on a single name in the directory the walk ended in,
  # without following a symbolic link there. No path is ever checked first and
  # used later, so there is no moment at which replacing a component with a
  # symbolic link could redirect an operation out of the root.
  class Jail
    # Canonical path of the root directory.
    getter root : String

    private MAX_SYMLINKS = 40
    private NOFOLLOW     = LibVFSAt::AT_SYMLINK_NOFOLLOW

    def initialize(root : String)
      @root = ::File.realpath(root)
      # Absolute link targets may name the root the way the caller did.
      @prefixes = [@root, ::File.expand_path(root)].uniq!
    end

    def open(path : String, mode : String, permissions = ::File::DEFAULT_CREATE_PERMISSIONS,
             encoding = nil, invalid = nil) : ::File
      parsed = OpenMode.parse(mode)
      flags = parsed.flags | LibC::O_NOFOLLOW | LibC::O_CLOEXEC
      locate(path, follow: !parsed.exclusive?) do |walk, name|
        fd = LocalFile.descriptor("Error opening file with mode '#{mode}'", path) do
          LibVFSAt.openat(walk.fd, name, flags, permissions.value.to_i32)
        end
        LocalFile.wrap(fd, host_path(walk, name), mode, encoding, invalid)
      end
    end

    def stat?(path : String, follow : Bool) : LibC::Stat?
      MAX_SYMLINKS.times do
        found = locate(path, follow) do |walk, name|
          stat = uninitialized LibC::Stat
          check("Unable to get file info", path, LibVFSAt.fstatat(walk.fd, name, pointerof(stat), NOFOLLOW))
          stat
        end
        # Replaced by a link since the walk looked at it, which has to be followed.
        next if follow && found.st_mode & LibC::S_IFMT == LibC::S_IFLNK
        return found
      end
      raise ::File::Error.from_os_error("Unable to get file info", Errno::ELOOP, file: path)
    rescue ::File::NotFoundError
      nil
    end

    def accessible?(path : String, mode : LibC::Int) : Bool
      locate(path, follow: true) do |walk, name|
        LibVFSAt.faccessat(walk.fd, name, mode, NOFOLLOW) == 0
      end
    rescue ::File::NotFoundError
      false
    end

    def delete(path : String) : Nil
      at(path, "Error deleting file") { |dir, name| LibVFSAt.unlinkat(dir, name, 0) }
    end

    def rmdir(path : String) : Nil
      at(path, "Unable to remove directory") { |dir, name| LibVFSAt.unlinkat(dir, name, LibVFSAt::AT_REMOVEDIR) }
    end

    def mkdir(path : String, mode : ::File::Permissions) : Nil
      at(path, "Unable to create directory") { |dir, name| LibVFSAt.mkdirat(dir, name, mode.value) }
    end

    def chmod(path : String, permissions : ::File::Permissions) : Nil
      at(path, "Error changing permissions", follow: true) do |dir, name|
        LibVFSAt.fchmodat(dir, name, permissions.value, NOFOLLOW)
      end
    end

    def chown(path : String, uid : Int, gid : Int) : Nil
      at(path, "Error changing owner", follow: true) do |dir, name|
        LibVFSAt.fchownat(dir, name, uid, gid, NOFOLLOW)
      end
    end

    def utime(path : String, atime : Time, mtime : Time) : Nil
      times = StaticArray[timespec(atime), timespec(mtime)]
      at(path, "Error setting time on file", follow: true) do |dir, name|
        LibVFSAt.utimensat(dir, name, times, NOFOLLOW)
      end
    end

    def rename(old_path : String, new_path : String) : Nil
      between(old_path, new_path, "Error renaming file", follow: false) do |old_dir, name, new_dir, new_name|
        LibVFSAt.renameat(old_dir, name, new_dir, new_name)
      end
    end

    def link(old_path : String, new_path : String) : Nil
      between(old_path, new_path, "Error creating link", follow: true) do |old_dir, name, new_dir, new_name|
        LibVFSAt.linkat(old_dir, name, new_dir, new_name, 0)
      end
    end

    # Creates a link, unless it can already be seen that it leads out of the
    # root. That is a courtesy only: links are checked whenever they are followed.
    def symlink(target : String, path : String) : Nil
      locate(path, follow: false) do |walk, name|
        check_target(target, walk.names)
        check("Error creating symlink", path, LibVFSAt.symlinkat(target, walk.fd, name))
      end
    end

    def readlink(path : String) : String
      locate(path, follow: false) do |walk, name|
        walk.readlink?(name) || begin
          stat?(path, follow: false) || raise walk.error(Errno::ENOENT)
          raise ::File::Error.from_os_error("Cannot read link", Errno::EINVAL, file: path)
        end
      end
    end

    # Path below the root with every symbolic link resolved.
    def realpath(path : String) : String
      locate(path, follow: true) { |walk, name| "/" + (walk.names + [name]).reject(".").join('/') }
    end

    def entries(path : String) : Array(String)
      flags = LibC::O_RDONLY | LibVFSAt::O_DIRECTORY | LibC::O_NOFOLLOW | LibC::O_CLOEXEC
      fd = locate(path, follow: true) do |walk, name|
        check("Error opening directory", path, LibVFSAt.openat(walk.fd, name, flags))
      end
      directory = LibVFSAt.fdopendir(fd)
      if directory.null?
        errno = Errno.value
        LibC.close(fd)
        raise ::File::Error.from_os_error("Error opening directory", errno, file: path)
      end
      begin
        read_entries(directory, path)
      ensure
        LibC.closedir(directory)
      end
    end

    private def read_entries(directory : LibC::DIR*, path : String) : Array(String)
      names = [] of String
      loop do
        Errno.value = Errno::NONE
        entry = LibC.readdir(directory)
        if entry.null?
          raise ::File::Error.from_os_error("Error reading directory entries", Errno.value, file: path) unless Errno.value.none?
          return names
        end
        names << String.new(entry.value.d_name.to_unsafe)
      end
    end

    # Yields the directory *path* leads to and the last name in it, which is "."
    # for that directory itself. With *follow*, the name was no symbolic link
    # when it was looked at; it must still be used in a way that follows none.
    private def locate(path : String, follow : Bool, & : JailWalk, String -> T) : T forall T
      pending = components(path)
      links = 0
      walk = JailWalk.new(@root, path)
      begin
        while name = pending.shift?
          case name
          when "."  then next
          when ".." then walk.leave; next
          end
          if pending.empty?
            target = walk.readlink?(name) if follow
            return yield walk, name unless target
          else
            target = walk.enter(name) || next
          end
          links += 1
          raise walk.error(Errno::ELOOP) if links > MAX_SYMLINKS
          if relative = below_root(target)
            walk.reset
            target = relative
          end
          raise walk.escape if target.starts_with?('/')
          raise walk.error(Errno::ENOENT) if target.empty? && relative.nil?
          target.split('/', remove_empty: true).reverse_each { |part| pending.unshift(part) }
        end
        yield walk, "."
      ensure
        walk.close
      end
    end

    # Splits a path given by the caller. Its `..` are resolved lexically and may
    # not lead above the root.
    private def components(path : String) : Deque(String)
      parts = Deque(String).new
      path.split('/', remove_empty: true) do |part|
        case part
        when "."  then next
        when ".." then parts.pop? || raise ::File::AccessDeniedError.new("Path escapes root jail", file: path)
        else           parts << part
        end
      end
      parts
    end

    # The part of an absolute link target below the root, nil if it is relative
    # or leads elsewhere. The result is walked like any other path, so it does
    # not matter if the tree changes after it was computed.
    private def below_root(target : String) : String?
      return unless target.starts_with?('/')
      strip_root(target) || strip_root(::File.realpath(target))
    rescue ::File::Error
      nil
    end

    private def strip_root(path : String) : String?
      @prefixes.each do |prefix|
        return "" if path == prefix
        prefix = "#{prefix}/" unless prefix.ends_with?('/')
        return path.lchop(prefix).lstrip('/') if path.starts_with?(prefix)
      end
    end

    private def check_target(target : String, directory : Array(String)) : Nil
      if target.starts_with?('/')
        path = below_root(target)
      else
        path = (directory + [target]).join('/')
      end
      raise ::File::AccessDeniedError.new("Symlink target escapes root jail", file: target) unless path
      components(path)
      locate(path, follow: true) { }
    rescue ex : ::File::AccessDeniedError
      raise ::File::AccessDeniedError.new("Symlink target escapes root jail", file: target)
    rescue ::File::Error
      # A dangling link is fine.
    end

    private def at(path : String, message : String, follow = false, & : LibC::Int, String -> LibC::Int) : Nil
      locate(path, follow) { |walk, name| check(message, path, yield(walk.fd, name)) }
    end

    private def between(old_path : String, new_path : String, message : String, follow : Bool,
                        & : LibC::Int, String, LibC::Int, String -> LibC::Int) : Nil
      locate(old_path, follow) do |from, name|
        locate(new_path, follow: false) do |target, new_name|
          check(message, old_path, yield(from.fd, name, target.fd, new_name), other: new_path)
        end
      end
    end

    private def check(message : String, path : String, result : LibC::Int, **options) : LibC::Int
      raise ::File::Error.from_os_error(message, Errno.value, **options, file: path) if result == -1
      result
    end

    private def host_path(walk : JailWalk, name : String) : String
      ::File.join([@root] + walk.names + [name])
    end

    private def timespec(time : Time) : LibC::Timespec
      spec = LibC::Timespec.new
      spec.tv_sec = typeof(spec.tv_sec).new(time.to_unix)
      spec.tv_nsec = typeof(spec.tv_nsec).new(time.nanosecond)
      spec
    end
  end
end
