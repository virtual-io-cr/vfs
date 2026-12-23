require "./spec_helper"

describe VFS::Glob do
  describe "basic patterns" do
    it "matches exact filenames" do
      vfs = VFS.memory
      vfs.file.write("/exact.txt", "")
      vfs.file.write("/other.txt", "")

      results = vfs.dir.glob("/exact.txt")
      results.should contain("/exact.txt")
      results.should_not contain("/other.txt")
    end

    it "matches with * wildcard" do
      vfs = VFS.memory
      vfs.file.write("/file1.txt", "")
      vfs.file.write("/file2.txt", "")
      vfs.file.write("/file.cr", "")

      results = vfs.dir.glob("/*.txt")
      results.should contain("/file1.txt")
      results.should contain("/file2.txt")
      results.should_not contain("/file.cr")
    end

    it "matches with ? wildcard" do
      vfs = VFS.memory
      vfs.file.write("/file1.txt", "")
      vfs.file.write("/file2.txt", "")
      vfs.file.write("/file10.txt", "")

      results = vfs.dir.glob("/file?.txt")
      results.should contain("/file1.txt")
      results.should contain("/file2.txt")
      results.should_not contain("/file10.txt")
    end

    it "matches with character classes" do
      vfs = VFS.memory
      vfs.file.write("/file1.txt", "")
      vfs.file.write("/file2.txt", "")
      vfs.file.write("/file3.txt", "")
      vfs.file.write("/filex.txt", "")

      results = vfs.dir.glob("/file[12].txt")
      results.should contain("/file1.txt")
      results.should contain("/file2.txt")
      results.should_not contain("/file3.txt")
      results.should_not contain("/filex.txt")
    end
  end

  describe "directory patterns" do
    it "matches files in subdirectories" do
      vfs = VFS.memory
      vfs.dir.mkdir("/sub")
      vfs.file.write("/sub/file.txt", "")
      vfs.file.write("/other.txt", "")

      results = vfs.dir.glob("/sub/*.txt")
      results.should contain("/sub/file.txt")
      results.should_not contain("/other.txt")
    end

    it "matches nested directory patterns" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/a/b/c")
      vfs.file.write("/a/b/c/deep.txt", "")

      results = vfs.dir.glob("/a/b/c/*.txt")
      results.should contain("/a/b/c/deep.txt")
    end

    it "matches directories themselves" do
      vfs = VFS.memory
      vfs.dir.mkdir("/dir1")
      vfs.dir.mkdir("/dir2")
      vfs.file.write("/file.txt", "")

      results = vfs.dir.glob("/dir*")
      results.should contain("/dir1")
      results.should contain("/dir2")
      results.should_not contain("/file.txt")
    end
  end

  describe "recursive patterns" do
    it "matches with ** at end" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/a/b/c")
      vfs.file.write("/a/file1.txt", "")
      vfs.file.write("/a/b/file2.txt", "")
      vfs.file.write("/a/b/c/file3.txt", "")

      results = vfs.dir.glob("/a/**")
      results.should contain("/a")
      results.should contain("/a/b")
      results.should contain("/a/b/c")
      results.should contain("/a/file1.txt")
      results.should contain("/a/b/file2.txt")
      results.should contain("/a/b/c/file3.txt")
    end

    it "matches with ** in middle" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/root/a/b/c")
      vfs.file.write("/root/file.txt", "")
      vfs.file.write("/root/a/file.txt", "")
      vfs.file.write("/root/a/b/file.txt", "")
      vfs.file.write("/root/a/b/c/file.txt", "")

      results = vfs.dir.glob("/root/**/*.txt")
      results.should contain("/root/file.txt")
      results.should contain("/root/a/file.txt")
      results.should contain("/root/a/b/file.txt")
      results.should contain("/root/a/b/c/file.txt")
    end

    it "matches deeply nested files" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/deep/1/2/3/4/5")
      vfs.file.write("/deep/1/2/3/4/5/deep.txt", "")

      results = vfs.dir.glob("/**/*.txt")
      results.should contain("/deep/1/2/3/4/5/deep.txt")
    end
  end

  describe "multiple patterns" do
    it "combines results from multiple patterns" do
      vfs = VFS.memory
      vfs.file.write("/file.txt", "")
      vfs.file.write("/file.cr", "")
      vfs.file.write("/file.md", "")

      results = vfs.dir.glob("/*.txt", "/*.cr")
      results.should contain("/file.txt")
      results.should contain("/file.cr")
      results.should_not contain("/file.md")
    end

    it "deduplicates overlapping patterns" do
      vfs = VFS.memory
      vfs.file.write("/file.txt", "")

      results = vfs.dir.glob("/*.txt", "/file.*")
      results.count { |result| result == "/file.txt" }.should eq(1)
    end
  end

  describe "relative patterns" do
    it "matches relative to current directory" do
      vfs = VFS.memory
      vfs.dir.mkdir("/work")
      vfs.dir.cd("/work")
      vfs.file.write("/work/local.txt", "")
      vfs.file.write("/other.txt", "")

      results = vfs.dir.glob("*.txt")
      results.any?(&.includes?("local.txt")).should be_true
      results.any?(&.includes?("other.txt")).should be_false
    end

    it "handles relative path with subdirectory" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/base/sub")
      vfs.dir.cd("/base")
      vfs.file.write("/base/sub/file.txt", "")

      results = vfs.dir.glob("sub/*.txt")
      results.any?(&.includes?("file.txt")).should be_true
    end

    it "handles ./ relative prefix" do
      vfs = VFS.memory
      vfs.dir.mkdir("/current")
      vfs.dir.cd("/current")
      vfs.file.write("/current/here.txt", "")

      results = vfs.dir.glob("./*.txt")
      results.any?(&.includes?("here.txt")).should be_true
    end
  end

  describe "edge cases" do
    it "returns empty array for no matches" do
      vfs = VFS.memory
      results = vfs.dir.glob("/*.nonexistent")
      results.should be_empty
    end

    it "handles empty directories" do
      vfs = VFS.memory
      vfs.dir.mkdir("/empty")
      results = vfs.dir.glob("/empty/*")
      results.should be_empty
    end

    it "sorts results" do
      vfs = VFS.memory
      vfs.file.write("/z.txt", "")
      vfs.file.write("/a.txt", "")
      vfs.file.write("/m.txt", "")

      results = vfs.dir.glob("/*.txt")
      # Results should be in sorted order
      sorted = results.sort
      results.should eq(sorted)
    end

    it "handles special characters in filenames" do
      vfs = VFS.memory
      vfs.file.write("/file-with-dash.txt", "")
      vfs.file.write("/file_with_underscore.txt", "")

      results = vfs.dir.glob("/*-with-*.txt")
      results.should contain("/file-with-dash.txt")
    end
  end

  describe "mixed files and directories" do
    it "includes both files and directories in results" do
      vfs = VFS.memory
      vfs.dir.mkdir("/mydir")
      vfs.file.write("/myfile.txt", "")

      results = vfs.dir.glob("/my*")
      results.should contain("/mydir")
      results.should contain("/myfile.txt")
    end

    it "filters correctly with extensions" do
      vfs = VFS.memory
      vfs.dir.mkdir("/directory.txt")
      vfs.file.write("/file.txt", "")

      results = vfs.dir.glob("/*.txt")
      results.should contain("/directory.txt")
      results.should contain("/file.txt")
    end
  end

  describe "with block" do
    it "yields each match to block" do
      vfs = VFS.memory
      vfs.file.write("/a.txt", "")
      vfs.file.write("/b.txt", "")

      yielded = [] of String
      vfs.dir.glob("/*.txt") { |path| yielded << path }

      yielded.should contain("/a.txt")
      yielded.should contain("/b.txt")
    end
  end

  describe "hardening: symlinks, dotfiles, and consecutive **" do
    it "does not follow symlinked directories when follow_symlinks is false" do
      vfs = VFS.memory
      vfs.dir.mkdir("/real")
      vfs.file.write("/real/a.txt", "a")
      vfs.dir.mkdir("/base")
      vfs.file.symlink("/real", "/base/link")

      results = vfs.dir.glob("/base/**/*.txt", follow_symlinks: false)
      results.should be_empty

      followed = vfs.dir.glob("/base/**/*.txt", follow_symlinks: true)
      followed.should contain("/base/link/a.txt")
    end

    it "terminates safely on circular directory symlinks even with follow_symlinks: true" do
      vfs = VFS.memory
      vfs.dir.mkdir("/loop")
      vfs.file.write("/loop/file.txt", "ok")
      vfs.file.symlink("/loop", "/loop/self")

      results = vfs.dir.glob("/loop/**/*.txt", follow_symlinks: true)
      results.should contain("/loop/file.txt")
    end

    it "collapses consecutive ** segments" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/x/y")
      vfs.file.write("/x/y/z.txt", "z")

      results = vfs.dir.glob("/x/**/**/**/*.txt")
      results.should eq(["/x/y/z.txt"])
    end

    it "respects DotFiles match option" do
      vfs = VFS.memory
      vfs.file.write("/.hidden.txt", "secret")
      vfs.file.write("/visible.txt", "public")

      default_results = vfs.dir.glob("/*.txt")
      default_results.should contain("/visible.txt")
      default_results.should_not contain("/.hidden.txt")

      dot_results = vfs.dir.glob("/*.txt", match: File::MatchOptions::DotFiles)
      dot_results.should contain("/visible.txt")
      dot_results.should contain("/.hidden.txt")
    end
  end
end
