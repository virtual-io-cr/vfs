require "./lib_at"

module VFS
  # :nodoc:
  # A position in a jailed directory tree, held as an open directory.
  #
  # Moves one component at a time and never lets the kernel follow a symbolic
  # link, so whatever happens to the tree meanwhile, the position stays inside
  # the root it started from.
  class JailWalk
    # Names of the directories entered since the root; none is a symbolic link.
    getter names = [] of String

    # Descriptor of the current directory, valid until the next move.
    getter fd : LibC::Int

    # Identity of every directory from the root to the current one.
    @identities = [] of {LibC::DevT, LibC::InoT}

    private OPEN_FLAGS   = LibVFSAt::OPEN_DIRECTORY | LibC::O_NOFOLLOW | LibC::O_CLOEXEC
    private TARGET_BYTES = 4096

    # *path* is what the caller asked for, used in error messages.
    def initialize(@root : String, @path : String)
      @fd = open_root
      @identities << identify(@fd)
    end

    def close : Nil
      LibC.close(@fd) unless @fd == -1
      @fd = -1
    end

    # Returns to the root.
    def reset : Nil
      replace(open_root)
      @names.clear
      @identities.clear
      @identities << identify(@fd)
    end

    # Enters the directory *name*. If it is a symbolic link, stays where it is
    # and returns the target of the link.
    def enter(name : String) : String?
      fd = LibVFSAt.openat(@fd, name, OPEN_FLAGS)
      if fd == -1
        error = Errno.value
        # A link is reported as ELOOP or ENOTDIR depending on the platform.
        if error.in?(Errno::ELOOP, Errno::ENOTDIR, Errno::EMLINK) && (target = readlink?(name))
          return target
        end
        raise error(error)
      end
      replace(fd)
      @names << name
      @identities << identify(fd)
      nil
    end

    # Goes back to the parent directory, which must still be the one this walk
    # came through: the current directory may have been moved elsewhere.
    def leave : Nil
      raise escape if @names.empty?
      fd = LibVFSAt.openat(@fd, "..", OPEN_FLAGS)
      raise error(Errno.value) if fd == -1
      replace(fd)
      @names.pop
      @identities.pop
      raise escape unless identify(fd) == @identities.last
    end

    # Target of the symbolic link *name*, or nil if it is not one or is missing.
    def readlink?(name : String) : String?
      buffer = uninitialized UInt8[TARGET_BYTES]
      size = LibVFSAt.readlinkat(@fd, name, buffer, buffer.size)
      if size == -1
        return if Errno.value.in?(Errno::EINVAL, Errno::ENOENT)
        raise error(Errno.value)
      end
      raise error(Errno::ENAMETOOLONG) if size == buffer.size
      String.new(buffer.to_unsafe, size)
    end

    def escape : ::File::AccessDeniedError
      ::File::AccessDeniedError.new("Path escapes root jail", file: @path)
    end

    def error(errno : Errno) : ::File::Error
      ::File::Error.from_os_error("Error resolving path", errno, file: @path)
    end

    private def open_root : LibC::Int
      fd = LibC.open(@root, OPEN_FLAGS)
      raise error(Errno.value) if fd == -1
      fd
    end

    private def replace(fd : LibC::Int) : Nil
      LibC.close(@fd)
      @fd = fd
    end

    private def identify(fd : LibC::Int) : {LibC::DevT, LibC::InoT}
      stat = uninitialized LibC::Stat
      raise error(Errno.value) if LibC.fstat(fd, pointerof(stat)) == -1
      {stat.st_dev, stat.st_ino}
    end
  end
end
