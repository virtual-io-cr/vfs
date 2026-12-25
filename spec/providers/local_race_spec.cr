require "../spec_helper"

# Runs operations on a jailed provider while a thread keeps replacing a
# component of the path with a symbolic link that leads out of the jail.
private class Attack
  getter base : String
  getter provider : VFS::LocalProvider
  getter vfs : VFS::FileSystem
  @cycles = Atomic(Int32).new(0)
  @stop = Atomic(Bool).new(false)

  DURATION = 250.milliseconds

  # *victim* is the swapped path in the jail, *decoy* what it is linked to.
  def self.run(victim : String, decoy : String, &operation : Attack ->) : Nil
    base = File.realpath(Dir.tempdir) + "/vfs_race_#{Random::Secure.hex(6)}"
    {"jail", "outside"}.each do |side|
      Dir.mkdir_p("#{base}/#{side}/d/sub")
      File.write("#{base}/#{side}/d/f", side)
      File.chmod("#{base}/#{side}/d/f", 0o644)
      File.write("#{base}/#{side}/d/only_#{side}", side)
    end
    begin
      attack = new(base)
      before = attack.outside
      attack.run("#{base}/jail/#{victim}", "#{base}/outside/#{decoy}", operation)
      attack.outside.should eq(before)
    ensure
      FileUtils.rm_rf(base)
    end
  end

  def initialize(@base : String)
    @provider = VFS::LocalProvider.new("#{@base}/jail")
    @vfs = VFS::FileSystem.new(@provider)
  end

  # Everything an operation could have changed outside of the jail.
  def outside
    Dir.glob("#{@base}/outside/**/*").sort.map do |path|
      info = File.info(path)
      {path, info.permissions, info.size, info.file? ? info.modification_time : nil}
    end
  end

  def run(victim : String, target : String, operation : Attack ->) : Nil
    aside = "#{victim}.aside"
    # Only system calls: the thread does not belong to the scheduler.
    thread = Thread.new do
      until @stop.get
        LibC.rename(victim, aside)
        LibC.symlink(target, victim)
        pause
        LibC.unlink(victim)
        LibC.rename(aside, victim)
        pause
        @cycles.add(1)
      end
    end
    succeeded = 0
    started = Time.instant
    begin
      while started.elapsed < DURATION || (succeeded == 0 && started.elapsed < 5.seconds)
        begin
          operation.call(self)
          succeeded += 1
        rescue File::Error
          # Losing the race is fine, escaping is not.
        end
      end
    ensure
      @stop.set(true)
      thread.join
    end
    succeeded.should be > 0
    @cycles.get.should be > 0
  end
end

# Only used by the attacking thread.
private RANDOM = Random.new

private def pause : Nil
  span = LibC::Timespec.new
  span.tv_nsec = typeof(span.tv_nsec).new(RANDOM.rand(60_000))
  LibC.nanosleep(pointerof(span), nil)
end

describe "VFS::LocalProvider under attack" do
  {"d" => "d", "d/f" => "d/f"}.each do |victim, decoy|
    describe "with #{victim} being swapped for a symbolic link" do
      it "reads only files of the jail" do
        Attack.run(victim, decoy) do |attack|
          attack.provider.read("/d/f").should eq("jail")
          attack.provider.info("/d/f").size.should eq(4)
        end
      end

      it "writes only files of the jail" do
        Attack.run(victim, decoy, &.provider.write("/d/f", "jail"))
      end

      it "changes attributes only in the jail" do
        Attack.run(victim, decoy, &.provider.chmod("/d/f", File::Permissions.new(0o600)))
        Attack.run(victim, decoy, &.provider.utime("/d/f", Time.unix(1), Time.unix(1)))
        Attack.run(victim, decoy, &.provider.chown("/d/f", -1, -1))
      end

      it "links only files of the jail" do
        Attack.run(victim, decoy) do |attack|
          attack.provider.link("/d/f", "/hard")
          begin
            attack.provider.read("/hard").should eq("jail")
          ensure
            attack.provider.delete_file("/hard")
          end
        end
      end
    end
  end

  # Losing the race between two steps leaves things behind, so every step that
  # needs a clean slate makes one first.
  it "creates only in the jail" do
    Attack.run("d", "d") do |attack|
      attack.provider.delete?("/d/new")
      attack.provider.open("/d/new", "x").close
    end
    Attack.run("d", "d", &.provider.write("/d/other", "x"))
    Attack.run("d", "d") do |attack|
      attack.provider.rmdir("/d/dir") rescue nil
      attack.provider.mkdir("/d/dir", File::Permissions.new(0o755))
    end
    Attack.run("d", "d") do |attack|
      attack.provider.delete?("/d/link")
      attack.provider.symlink("f", "/d/link")
    end
    Attack.run("d", "d", &.provider.tempfile("temp", dir: "/d").close)
  end

  it "deletes and renames only in the jail" do
    Attack.run("d", "d") do |attack|
      attack.provider.write("/new", "jail")
      attack.provider.rename("/new", "/d/f")
    end
    Attack.run("d", "d") do |attack|
      attack.provider.write("/d/f", "jail") rescue nil
      attack.provider.delete_file("/d/f")
    end
    Attack.run("d", "d") do |attack|
      attack.provider.rename("/stolen", "/d/sub") rescue nil
      attack.provider.rename("/d/sub", "/stolen")
    end
    Attack.run("d", "d", &.provider.rmdir("/d/sub"))
  end

  it "lists only directories of the jail" do
    Attack.run("d", "d") do |attack|
      attack.provider.entries("/d").should_not contain("only_outside")
      attack.provider.info?("/d/only_outside").should be_nil
      attack.provider.readable?("/d/only_outside").should be_false
    end
  end
end
