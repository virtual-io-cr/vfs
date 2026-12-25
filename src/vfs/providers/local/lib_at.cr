require "c/dirent"
require "c/fcntl"
require "c/sys/stat"
require "c/unistd"

# :nodoc:
# Directory-relative system calls, which Crystal's `LibC` does not bind.
lib LibVFSAt
  {% if flag?(:darwin) %}
    AT_SYMLINK_NOFOLLOW = 0x20
    AT_REMOVEDIR        = 0x80
    # `O_SEARCH`: needs search but not read permission on the directory.
    OPEN_DIRECTORY = 0x40100000
    O_DIRECTORY    =   0x100000
  {% elsif flag?(:linux) %}
    AT_SYMLINK_NOFOLLOW = 0x100
    AT_REMOVEDIR        = 0x200
    # `O_PATH | O_DIRECTORY`: needs search but not read permission.
    OPEN_DIRECTORY = {{ flag?(:aarch64) || flag?(:arm) ? 0o10040000 : 0o10200000 }}
    O_DIRECTORY    = {{ flag?(:aarch64) || flag?(:arm) ? 0o40000 : 0o200000 }}
  {% else %}
    # The BSDs. Not covered by CI.
    AT_SYMLINK_NOFOLLOW = {{ flag?(:openbsd) ? 0x2 : (flag?(:dragonfly) ? 0x1 : 0x200) }}
    AT_REMOVEDIR        = {{ flag?(:openbsd) ? 0x8 : (flag?(:dragonfly) ? 0x2 : 0x800) }}
    O_DIRECTORY         = {{ flag?(:dragonfly) ? 0x8000000 : (flag?(:netbsd) ? 0x200000 : 0x20000) }}
    OPEN_DIRECTORY      = O_DIRECTORY
  {% end %}

  {% if flag?(:darwin) && flag?(:x86_64) %}
    fun fstatat = "fstatat$INODE64"(dirfd : LibC::Int, name : LibC::Char*, stat : LibC::Stat*, flags : LibC::Int) : LibC::Int
    fun fdopendir = "fdopendir$INODE64"(fd : LibC::Int) : LibC::DIR*
  {% else %}
    fun fstatat(dirfd : LibC::Int, name : LibC::Char*, stat : LibC::Stat*, flags : LibC::Int) : LibC::Int
    fun fdopendir(fd : LibC::Int) : LibC::DIR*
  {% end %}

  fun openat(dirfd : LibC::Int, name : LibC::Char*, flags : LibC::Int, ...) : LibC::Int
  fun faccessat(dirfd : LibC::Int, name : LibC::Char*, mode : LibC::Int, flags : LibC::Int) : LibC::Int
  fun fchmodat(dirfd : LibC::Int, name : LibC::Char*, mode : LibC::ModeT, flags : LibC::Int) : LibC::Int
  fun fchownat(dirfd : LibC::Int, name : LibC::Char*, uid : LibC::UidT, gid : LibC::GidT, flags : LibC::Int) : LibC::Int
  fun utimensat(dirfd : LibC::Int, name : LibC::Char*, times : LibC::Timespec[2], flags : LibC::Int) : LibC::Int
  fun mkdirat(dirfd : LibC::Int, name : LibC::Char*, mode : LibC::ModeT) : LibC::Int
  fun unlinkat(dirfd : LibC::Int, name : LibC::Char*, flags : LibC::Int) : LibC::Int
  fun renameat(from : LibC::Int, name : LibC::Char*, to : LibC::Int, new_name : LibC::Char*) : LibC::Int
  fun linkat(from : LibC::Int, name : LibC::Char*, to : LibC::Int, new_name : LibC::Char*, flags : LibC::Int) : LibC::Int
  fun symlinkat(target : LibC::Char*, dirfd : LibC::Int, name : LibC::Char*) : LibC::Int
  fun readlinkat(dirfd : LibC::Int, name : LibC::Char*, buffer : UInt8*, size : LibC::SizeT) : LibC::SSizeT
end
