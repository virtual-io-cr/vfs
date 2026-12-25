module VFS
  # :nodoc:
  # A `::File` made from a descriptor that is already open.
  class LocalFile < ::File
    def self.wrap(fd : LibC::Int, path : String, mode : String, encoding = nil, invalid = nil) : LocalFile
      # Same choice as Crystal's event loop makes in `File.open`.
      blocking = {{ flag?(:darwin) }}
      IO::FileDescriptor.set_blocking(fd, false) unless blocking
      new(path, fd, mode, blocking, encoding, invalid)
    end

    # Runs an `open` system call, which can block on a FIFO, without holding up
    # other fibers where the runtime supports that.
    def self.descriptor(message : String, path : String, & : -> LibC::Int) : LibC::Int
      fd, errno = {% if ::Fiber.class.has_method?(:syscall) %}
                    ::Fiber.syscall { result = yield; {result, Errno.value} }
                  {% else %}
                    begin
                      result = yield
                      {result, Errno.value}
                    end
                  {% end %}
      raise ::File::Error.from_os_error(message, errno, file: path) if fd == -1
      fd
    end
  end
end
